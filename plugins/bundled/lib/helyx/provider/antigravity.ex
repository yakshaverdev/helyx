defmodule Helyx.Provider.Antigravity do
  @moduledoc """
  A connected harness control-plane adapter (ADR 0007, ADR 0016) that drives
  the Antigravity CLI (`agy acp`) over the Agent Client Protocol (ACP v1):
  JSON-RPC lines on stdio (`docs/research/agent-client-protocols.md`). The model
  ref is `antigravity/<model>`; the `:program` option overrides the executable
  (default `agy`).

  Sign in once through the official Antigravity CLI (`agy login`, `agy acp
  --login`, or interactive `agy`); `agy acp` reuses the cached credentials.

  One program serves the session's provider process and runs its own native
  tools. `initialize`, `session/new` (or `session/load` of a stored id), and
  ACP model selection (`session/set_config_option` / `session/set_model`) run
  at init before the first prompt; a turn is one `session/prompt`, its
  `session/update` notifications stream the reply, and an interrupt is
  `session/cancel`.

  `status/0` probes `agy acp` without sending a prompt to discover the models
  available to the signed-in account, deduplicating concurrent probes and
  caching the result briefly in memory (retaining the last good model list on
  transient probe errors). ACP has no sandbox or approval policy, so the
  permission mode decides how Helyx answers `session/request_permission`:
  `:supervised` asks the session for every request, `:auto_accept_edits` allows
  reads and edits and asks for the rest, and `:auto` and `:full_access` allow
  all (except `edit`, `delete`, and `move` in `:plan` interaction mode, which
  always ask). Plan mode selects the agent's `plan` session mode when it
  offers one. A
  running transport gives the program the `/mcp` server of the Helyx tools as
  an HTTP `mcpServers` entry with a bearer header.
  """

  @behaviour Helyx.Provider

  alias Helyx.HarnessIO
  alias Helyx.HarnessIO.ACP

  @program "agy"
  @args ~w(acp)
  @cache_key :antigravity_models_cache
  @probes_key :antigravity_active_probes
  @ok_ttl_ms 60_000
  @err_ttl_ms 5_000
  @default_wait_ms 5_000

  @impl true
  def id, do: "antigravity"

  @impl true
  defdelegate release(handles, mode, deadline), to: HarnessIO

  @doc false
  def discover(opts \\ []) do
    ACP.probe(id(), @program, @args, opts)
  end

  @doc false
  def status(opts \\ []) do
    program = Keyword.get(opts, :program, @program)
    custom_env? = custom_env?(opts)
    use_cache? = not custom_env? and Keyword.get(opts, :cache, program == @program)

    case HarnessIO.find(program) do
      {:error, _reason} ->
        if use_cache?, do: clear_cache()
        %{kind: :harness, available: false, models: [], model_info: [], reason: :not_found}

      {:ok, exe} ->
        exe |> fetch_discovery(use_cache?, opts) |> to_status()
    end
  end

  @impl true
  def init(model, tools, opts) do
    case ACP.init(id(), @program, @args, tools, Keyword.put(opts, :model, model)) do
      {:ok, %ACP.State{discovered: %{models: [_ | _]} = discovered} = state} ->
        maybe_warm_cache(opts, discovered)
        {:ok, state}

      other ->
        other
    end
  end

  @impl true
  defdelegate request(request, from, state), to: ACP

  @impl true
  defdelegate info(message, state), to: ACP

  defp fetch_discovery(exe, true, opts) do
    now = System.monotonic_time(:millisecond)

    case lookup_cache(exe, now) do
      {:hit, result} -> result
      {:miss, last_ok} -> single_flight(exe, last_ok, System.monotonic_time(:microsecond), opts)
    end
  end

  defp fetch_discovery(_exe, false, opts), do: discover(opts)

  defp maybe_warm_cache(opts, discovered) do
    with false <- custom_env?(opts),
         @program <- Keyword.get(opts, :program, @program),
         {:ok, exe} <- HarnessIO.find(@program) do
      with_cache_lock(fn -> put_cache(exe, {:ok, discovered}, {:ok, discovered}, @ok_ttl_ms) end)
    else
      _ -> :ok
    end
  end

  defp custom_env?(opts) do
    case Keyword.get(opts, :env) do
      nil -> false
      %{} = map -> map_size(map) > 0
      [] -> false
      _other -> true
    end
  end

  defp to_status({:ok, %{models: [], effort: _effort}}),
    do: %{kind: :harness, available: true, models: [], model_info: [], reason: :no_models}

  defp to_status({:ok, %{models: models, effort: effort} = discovered}) do
    sorted = Enum.sort_by(models, &elem(&1, 0))
    current_model = Map.get(discovered, :current_model)
    {levels, default} = effort || {[], nil}

    model_info =
      sorted
      |> Helyx.ModelInfo.listing(:unknown, nil)
      |> Enum.map(fn entry ->
        if entry.id == current_model,
          do: %{entry | effort_levels: levels, default_effort: default},
          else: entry
      end)

    %{
      kind: :harness,
      available: true,
      models: Enum.map(sorted, &elem(&1, 0)),
      model_info: model_info
    }
  end

  defp to_status({:error, :not_found}),
    do: %{kind: :harness, available: false, models: [], model_info: [], reason: :not_found}

  defp to_status({:error, :unauthenticated}),
    do: %{kind: :harness, available: false, models: [], model_info: [], reason: :unauthenticated}

  defp to_status({:error, _reason}),
    do: %{kind: :harness, available: true, models: [], model_info: [], reason: :unavailable}

  # Deduplicate concurrent probes per executable via one self-terminating process.
  defp single_flight(exe, last_ok, started_at, opts) do
    wait_ms = Keyword.get(opts, :timeout_ms, @default_wait_ms) + 750
    ref = make_ref()

    case join_or_start_probe(exe, started_at, opts, ref) do
      {:hit, result} -> result
      {:wait, pid} -> await_probe(exe, pid, ref, wait_ms, last_ok)
    end
  end

  defp join_or_start_probe(exe, started_at, opts, ref) do
    parent = self()

    with_cache_lock(fn ->
      case lookup_cache(exe, System.monotonic_time(:millisecond)) do
        {:hit, result} -> {:hit, result}
        {:miss, _last_ok} -> join_or_start_locked(exe, started_at, opts, parent, ref)
      end
    end)
  end

  defp join_or_start_locked(exe, started_at, opts, parent, ref) do
    probes = Application.get_env(:helyx_plugins, @probes_key, %{})
    pid = Map.get(probes, exe)

    if is_pid(pid) and Process.alive?(pid) do
      send(pid, {:wait, parent, ref})
      {:wait, pid}
    else
      pid = spawn(fn -> run_probe(exe, started_at, opts, [{parent, ref}]) end)
      Application.put_env(:helyx_plugins, @probes_key, Map.put(probes, exe, pid))
      {:wait, pid}
    end
  end

  defp run_probe(exe, started_at, opts, initial_waiters) do
    result = discover(opts)
    effective = finish_probe(exe, result, started_at, opts)
    for {pid, ref} <- drain_waiters(initial_waiters), do: send(pid, {ref, effective})
  after
    clear_probe(exe, self())
  end

  defp finish_probe(exe, result, started_at, opts) do
    me = self()

    with_cache_lock(fn ->
      effective = record_probe_result_locked(exe, result, started_at, opts)
      delete_probe_locked(exe, me)
      effective
    end)
  end

  defp clear_probe(exe, me),
    do: with_cache_lock(fn -> delete_probe_locked(exe, me) end)

  defp delete_probe_locked(exe, me) do
    probes = Application.get_env(:helyx_plugins, @probes_key, %{})

    if Map.get(probes, exe) == me do
      Application.put_env(:helyx_plugins, @probes_key, Map.delete(probes, exe))
    end
  end

  defp drain_waiters(waiters) do
    receive do
      {:wait, pid, ref} -> drain_waiters([{pid, ref} | waiters])
    after
      0 -> waiters
    end
  end

  defp await_probe(exe, pid, ref, wait_ms, last_ok) do
    mon = Process.monitor(pid)

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])
        result

      {:DOWN, ^mon, :process, ^pid, _reason} ->
        case lookup_cache(exe, System.monotonic_time(:millisecond)) do
          {:hit, result} -> result
          {:miss, cached_ok} -> cached_ok || last_ok || {:error, :unavailable}
        end
    after
      wait_ms ->
        Process.demonitor(mon, [:flush])
        last_ok || {:error, :unavailable}
    end
  end

  defp record_probe_result_locked(exe, result, started_at, opts) do
    case current_cache(exe) do
      {cur_result, _cur_ok, updated_at}
      when updated_at > started_at and (elem(result, 0) == :error or elem(cur_result, 0) == :ok) ->
        cur_result

      {_cur_result, cur_ok, _updated_at} ->
        write_probe_result(exe, result, cur_ok, opts)

      nil ->
        write_probe_result(exe, result, nil, opts)
    end
  end

  defp write_probe_result(exe, {:ok, _} = ok, _last_ok, opts) do
    ttl = Keyword.get(opts, :ok_ttl_ms, @ok_ttl_ms)
    put_cache(exe, ok, ok, ttl)
    ok
  end

  defp write_probe_result(exe, {:error, reason} = err, _last_ok, opts)
       when reason in [:not_found, :unauthenticated] do
    ttl = Keyword.get(opts, :err_ttl_ms, @err_ttl_ms)
    put_cache(exe, err, nil, ttl)
    err
  end

  defp write_probe_result(exe, {:error, _} = err, last_ok, opts) do
    ttl = Keyword.get(opts, :err_ttl_ms, @err_ttl_ms)
    effective = last_ok || err
    put_cache(exe, effective, last_ok, ttl)
    effective
  end

  defp current_cache(exe) do
    case Application.get_env(:helyx_plugins, @cache_key) do
      {^exe, result, last_ok, updated_at, _expires_at} -> {result, last_ok, updated_at}
      _other -> nil
    end
  end

  defp lookup_cache(exe, now) do
    case Application.get_env(:helyx_plugins, @cache_key) do
      {^exe, result, _last_ok, _updated_at, expires_at} when expires_at > now -> {:hit, result}
      {^exe, _result, last_ok, _updated_at, _expires_at} -> {:miss, last_ok}
      _other -> {:miss, nil}
    end
  end

  defp put_cache(exe, result, last_ok, ttl) do
    updated_at = System.monotonic_time(:microsecond)
    expires_at = System.monotonic_time(:millisecond) + ttl

    Application.put_env(
      :helyx_plugins,
      @cache_key,
      {exe, result, last_ok, updated_at, expires_at}
    )

    :ok
  end

  defp with_cache_lock(fun) do
    :global.trans({{__MODULE__, :cache}, self()}, fun, [node()])
  end

  @doc false
  def clear_cache do
    with_cache_lock(fn -> Application.delete_env(:helyx_plugins, @cache_key) end)
    :ok
  end
end
