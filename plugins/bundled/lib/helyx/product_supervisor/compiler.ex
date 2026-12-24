defmodule Helyx.ProductSupervisor.Compiler do
  @moduledoc false
  # Compiles an immutable Elixir source snapshot inside an isolated OS BEAM
  # subprocess under `Helyx.Watchdog` so compile errors, `@compile :autoload`,
  # or timeouts never mutate or delete modules loaded in the live server VM.

  alias Helyx.Watchdog
  alias Helyx.Watchdog.Group

  @release_budget_ms 5_000
  @max_mkdir_attempts 8

  @runner_source """
  [_runner, req_path] = Enum.map(:init.get_plain_arguments(), &:unicode.characters_to_binary/1)
  req = req_path |> File.read!() |> :erlang.binary_to_term()
  _ = File.rm(req_path)

  true = :code.set_path(req.paths)

  for app <- req.loaded_apps do
    _ = Application.load(app)
  end

  defmodule HelyxReloadRunnerHelper do
    def decode({:"$helyx_regex", source, opts}), do: Regex.compile!(source, opts)
    def decode([]), do: []
    def decode([h | t]), do: [decode(h) | decode(t)]
    def decode(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.map(&decode/1) |> List.to_tuple()
    def decode(m) when is_map(m), do: m |> Map.to_list() |> Map.new(fn {k, v} -> {decode(k), decode(v)} end)
    def decode(other), do: other

    def contains_sentinel?(sentinel, sentinel), do: true
    def contains_sentinel?([h | t], sentinel), do: contains_sentinel?(h, sentinel) or contains_sentinel?(t, sentinel)
    def contains_sentinel?(t, sentinel) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.any?(&contains_sentinel?(&1, sentinel))
    def contains_sentinel?(m, sentinel) when is_map(m), do: m |> Map.to_list() |> Enum.any?(fn {k, v} -> contains_sentinel?(k, sentinel) or contains_sentinel?(v, sentinel) end)
    def contains_sentinel?(_other, _sentinel), do: false

    def source_line(stack, file, fallback) do
      Enum.find_value(stack, fallback, fn
        {_m, _f, _a, loc} when is_list(loc) ->
          case {Keyword.get(loc, :file), Keyword.get(loc, :line)} do
            {f, line} when (is_list(f) or is_binary(f)) and is_integer(line) ->
              if Path.expand(to_string(f)) == file, do: line

            _other ->
              nil
          end

        _other ->
          nil
      end)
    end

    def format_diagnostic(%{message: message, position: position}) do
      text =
        if is_binary(message) or is_list(message),
          do: IO.iodata_to_binary(message),
          else: inspect(message)

      %{message: text, position: position}
    end

    def start_env_tracer(sentinel) do
      collector = spawn_link(fn -> trace_loop(sentinel, %{}, false) end)
      :erlang.trace(self(), true, [:call, :set_on_spawn, {:tracer, collector}])

      for mfa <- [
            {Application, :compile_env, :_},
            {Application, :compile_env!, :_},
            {Application, :"MACRO-compile_env", :_},
            {Application, :"MACRO-compile_env!", :_}
          ] do
        :erlang.trace_pattern(mfa, [{:_, [], [{:exception_trace}]}], [:local])
      end

      for mfa <- [
            {Application, :get_env, :_},
            {Application, :fetch_env, :_},
            {Application, :fetch_env!, :_},
            {Application, :get_all_env, :_},
            {:application, :get_env, :_},
            {:application, :get_all_env, :_}
          ] do
        :erlang.trace_pattern(mfa, [{:_, [], [{:return_trace}]}], [:local])
      end

      collector
    end

    def stop_env_tracer(collector) do
      :erlang.trace(self(), false, [:call, :set_on_spawn])
      ref = :erlang.trace_delivered(self())

      receive do
        {:trace_delivered, _, ^ref} -> :ok
      end

      send(collector, {:finish, self()})

      receive do
        {:env_trace_result, tainted?} -> tainted?
      end
    end

    defp trace_loop(sentinel, depths, tainted?) do
      receive do
        {:trace, pid, :call, {Application, fun, _args}}
        when fun in [:compile_env, :compile_env!, :"MACRO-compile_env", :"MACRO-compile_env!"] ->
          trace_loop(sentinel, Map.update(depths, pid, 1, &(&1 + 1)), tainted?)

        {:trace, pid, tag, {Application, fun, _arity}, _val}
        when tag in [:return_from, :exception_from] and
               fun in [:compile_env, :compile_env!, :"MACRO-compile_env", :"MACRO-compile_env!"] ->
          next = max(Map.get(depths, pid, 1) - 1, 0)
          depths = if next == 0, do: Map.delete(depths, pid), else: Map.put(depths, pid, next)
          trace_loop(sentinel, depths, tainted?)

        {:trace, pid, :return_from, {mod, fun, _arity}, val}
        when (mod == Application and fun in [:get_env, :fetch_env, :fetch_env!, :get_all_env]) or
               (mod == :application and fun in [:get_env, :get_all_env]) ->
          hit? =
            tainted? or
              (Map.get(depths, pid, 0) == 0 and contains_sentinel?(val, sentinel))

          trace_loop(sentinel, depths, hit?)

        {:finish, from} ->
          send(from, {:env_trace_result, tainted?})

        _other ->
          trace_loop(sentinel, depths, tainted?)
      end
    end

    def compile(source, file, sentinel) do
      case Code.string_to_quoted(source, file: file) do
        {:error, {meta, message, token}} ->
          {:error, {:syntax, meta, message, token}}

        {:ok, _quoted} ->
          collector = start_env_tracer(sentinel)

          {outcome, diagnostics} =
            Code.with_diagnostics(fn ->
              try do
                {:ok, Code.compile_string(source, file)}
              rescue
                exception -> {:error, {:exception, exception, __STACKTRACE__}}
              catch
                kind, reason -> {:error, {:caught, kind, reason, __STACKTRACE__}}
              end
            end)

          tainted? = stop_env_tracer(collector)
          finish_compile(outcome, diagnostics, file, sentinel, tainted?)
      end
    end

    defp finish_compile({:ok, binaries}, _diagnostics, _file, {:"$helyx_unportable", nonce}, tainted?) do
      if tainted? or Enum.any?(binaries, fn {_mod, bin} -> :binary.match(bin, nonce) != :nomatch end) do
        {:error,
         {:compile,
          [
            %{
              message:
                "cannot compile in isolated VM: compile-time Application env read returned a non-portable value",
              position: nil
            }
          ]}}
      else
        {:ok, binaries}
      end
    end

    defp finish_compile({:error, {:exception, exception, stack}}, diagnostics, file, _sentinel, _tainted?) do
      errors = Enum.filter(diagnostics, &(&1.severity == :error))

      if errors != [] do
        {:error, {:compile, Enum.map(errors, &format_diagnostic/1)}}
      else
        pos = source_line(stack, file, Map.get(exception, :line))
        {:error, {:compile, [%{message: Exception.format_banner(:error, exception), position: pos}]}}
      end
    end

    defp finish_compile({:error, {:caught, kind, reason, stack}}, _diagnostics, file, _sentinel, _tainted?) do
      pos = source_line(stack, file, nil)
      {:error, {:compile, [%{message: Exception.format_banner(kind, reason), position: pos}]}}
    end
  end

  for {app, encoded_entries} <- req.app_envs do
    entries = HelyxReloadRunnerHelper.decode(encoded_entries)
    keep = MapSet.new(entries, &elem(&1, 0))

    for {existing_key, _val} <- Application.get_all_env(app),
        not MapSet.member?(keep, existing_key) do
      Application.delete_env(app, existing_key, persistent: false)
    end

    if entries != [] do
      Application.put_all_env([{app, entries}], persistent: false)
    end
  end

  if req.mix_env != nil and Code.ensure_loaded?(Mix) do
    _ = Application.ensure_all_started(:mix)
    if function_exported?(Mix, :env, 1), do: Mix.env(req.mix_env)

    case req.mix_project do
      {cfg, file} ->
        decoded_cfg = HelyxReloadRunnerHelper.decode(cfg)
        quoted_proj = quote do: def project, do: unquote(Macro.escape(decoded_cfg))
        Module.create(HelyxReloadRunnerMixProject, quoted_proj, Macro.Env.location(__ENV__))
        Mix.Project.push(HelyxReloadRunnerMixProject, file)

      nil ->
        :ok
    end
  end

  :persistent_term.put(:helyx_reload_sentinel, req.sentinel)

  defmodule HelyxReloadCompileEnvTracer do
    def trace({:compile_env, app, key_path, return}, env) do
      sentinel = :persistent_term.get(:helyx_reload_sentinel)

      if HelyxReloadRunnerHelper.contains_sentinel?(return, sentinel) do
        raise CompileError,
          file: env.file,
          line: env.line,
          description:
            "cannot compile in isolated VM: Application.compile_env(\#{inspect(app)}, \#{inspect(key_path)}) references a non-portable value"
      end

      :ok
    end

    def trace(_event, _env), do: :ok
  end

  compiler_opts = Keyword.put(req.compiler_options, :tracers, [HelyxReloadCompileEnvTracer])
  Code.compiler_options(compiler_opts)

  result = HelyxReloadRunnerHelper.compile(req.source, req.file, req.sentinel)

  tmp_result = req.result_path <> ".tmp"
  File.write!(tmp_result, :erlang.term_to_binary(result))
  File.rename!(tmp_result, req.result_path)
  """

  @eval_expr ~S"[R | _] = init:get_plain_arguments(), " <>
               ~S"{ok, _} = application:ensure_all_started(elixir), " <>
               ~S"'Elixir.Code':eval_file(unicode:characters_to_binary(R)), " <>
               ~S"erlang:halt(0)."

  @type spec :: %{erl: String.t(), elixir_ebin: String.t()}

  @doc false
  @spec resolve(term()) :: {:ok, spec()} | {:error, :compiler_unavailable}
  def resolve(:auto) do
    erl = Path.join([to_string(:code.root_dir()), "bin", "erl"])
    resolve_with_erl(erl)
  end

  def resolve(erl) when is_binary(erl) and erl != "", do: resolve_with_erl(erl)
  def resolve(_other), do: {:error, :compiler_unavailable}

  @doc false
  @spec record_reloaded_beams([{module(), binary()}]) :: :ok
  def record_reloaded_beams(binaries) do
    for {mod, bin} <- binaries do
      :persistent_term.put({__MODULE__, :overlay, mod}, {mod.module_info(:md5), bin})
    end

    :ok
  end

  @doc false
  @spec active_overlay_beams() :: %{module() => binary()}
  def active_overlay_beams do
    for {{__MODULE__, :overlay, mod} = key, {md5, bin}} <- :persistent_term.get(),
        reduce: %{} do
      acc ->
        if current_module_md5?(mod, md5) do
          Map.put(acc, mod, bin)
        else
          :persistent_term.erase(key)
          acc
        end
    end
  end

  @doc false
  @spec compile(spec(), Path.t(), binary(), pos_integer(), reference()) ::
          {:ok, [{module(), binary()}]} | {:error, term()} | :cancelled
  def compile(spec, abs_path, source, timeout_ms, parent_ref) do
    dir = make_workspace!()

    try do
      paths = prepare_workspace!(dir, abs_path, source)
      run_subprocess(spec, dir, paths.runner, paths.request, paths.result, timeout_ms, parent_ref)
    rescue
      exception -> {:error, {:compile_crashed, exception.__struct__}}
    catch
      kind, _reason -> {:error, {:compile_crashed, kind}}
    after
      File.rm_rf(dir)
    end
  end

  defp current_module_md5?(mod, md5) do
    :code.is_loaded(mod) != false and mod.module_info(:md5) == md5
  rescue
    UndefinedFunctionError -> false
  end

  defp resolve_with_erl(erl) do
    with erl_bin when is_binary(erl_bin) <- System.find_executable(erl),
         perl when is_binary(perl) <- System.find_executable("perl"),
         elixir_dir when is_list(elixir_dir) <- :code.lib_dir(:elixir),
         ebin_str = Path.join(List.to_string(elixir_dir), "ebin"),
         true <- File.regular?(Path.join(ebin_str, "Elixir.Kernel.ParallelCompiler.beam")) do
      {:ok, %{erl: erl_bin, elixir_ebin: ebin_str}}
    else
      _other -> {:error, :compiler_unavailable}
    end
  end

  defp make_workspace!, do: make_workspace!(@max_mkdir_attempts)

  defp make_workspace!(0), do: raise("unable to allocate unique reload workspace")

  defp make_workspace!(attempts) do
    token = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    dir = Path.expand(Path.join(System.tmp_dir!(), "helyx-reload-#{token}"))

    case File.mkdir(dir) do
      :ok ->
        File.chmod!(dir, 0o700)
        dir

      {:error, :eexist} ->
        make_workspace!(attempts - 1)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "make directory", path: dir
    end
  end

  defp prepare_workspace!(dir, abs_path, source) do
    overlay_dir = Path.join(dir, "overlay")
    runner_path = Path.join(dir, "runner.exs")
    req_path = Path.join(dir, "request.etf")
    result_path = Path.join(dir, "result.etf")

    File.mkdir!(overlay_dir)

    for {mod, bin} <- active_overlay_beams() do
      File.write!(Path.join(overlay_dir, "#{mod}.beam"), bin)
    end

    nonce = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    sentinel = {:"$helyx_unportable", nonce}
    {mix_env, mix_project} = current_mix(sentinel)

    request = %{
      file: abs_path,
      source: source,
      result_path: result_path,
      sentinel: sentinel,
      paths: child_code_paths(overlay_dir),
      loaded_apps: Enum.map(Application.loaded_applications(), &elem(&1, 0)),
      app_envs: snapshot_app_envs(sentinel),
      mix_env: mix_env,
      mix_project: mix_project,
      compiler_options: portable_compiler_options()
    }

    File.write!(runner_path, @runner_source)
    File.write!(req_path, :erlang.term_to_binary(request))
    File.chmod!(req_path, 0o600)
    %{runner: runner_path, request: req_path, result: result_path}
  end

  defp run_subprocess(spec, dir, runner_path, req_path, result_path, timeout_ms, parent_ref) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    cwd = subprocess_cwd(dir)
    fnu = if :file.native_name_encoding() == :utf8, do: ["+fnu"], else: []
    sched = Integer.to_string(min(:erlang.system_info(:schedulers_online), 2))

    argv =
      [spec.erl, "-noshell", "-noinput", "+S", "#{sched}:#{sched}"] ++
        fnu ++
        [
          "-pa",
          spec.elixir_ebin,
          "-eval",
          @eval_expr,
          "-extra",
          runner_path,
          req_path
        ]

    opts = [
      hold: false,
      deadline: deadline,
      env: [{"ERL_CRASH_DUMP", "/dev/null"}],
      unset: ["ERL_FLAGS", "ERL_AFLAGS", "ERL_ZFLAGS"]
    ]

    case Watchdog.start(argv, cwd, nil, opts) do
      {:started, port, _pre, handles} ->
        await(port, handles, result_path, deadline, parent_ref)

      {:error, _reason} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, :compile_timeout}
        else
          {:error, {:compile_crashed, :watchdog_failed}}
        end
    end
  end

  defp await(port, handles, result_path, deadline, parent_ref) do
    rem_ms = deadline - System.monotonic_time(:millisecond)

    if rem_ms <= 0 do
      stop_watchdog(port, handles, :cancel)
      {:error, :compile_timeout}
    else
      receive do
        :cancel ->
          stop_watchdog(port, handles, :cancel)
          :cancelled

        {:DOWN, ^parent_ref, :process, _pid, _reason} ->
          stop_watchdog(port, handles, :cancel)
          :cancelled

        {^port, {:data, _chunk}} ->
          await(port, handles, result_path, deadline, parent_ref)

        {^port, {:exit_status, status}} ->
          stop_watchdog(port, handles, :deliver)
          decode_result(result_path, status)
      after
        rem_ms ->
          stop_watchdog(port, handles, :cancel)
          {:error, :compile_timeout}
      end
    end
  end

  defp stop_watchdog(port, handles, mode) do
    Watchdog.close(port)

    Group.release(
      handles,
      mode,
      System.monotonic_time(:millisecond) + @release_budget_ms
    )
  rescue
    ErlangError -> :ok
  end

  defp decode_result(result_path, status) do
    case File.read(result_path) do
      {:ok, bin} ->
        :erlang.binary_to_term(bin)

      {:error, _reason} ->
        {:error, {:compile_crashed, {:exit_status, status}}}
    end
  end

  defp subprocess_cwd(fallback) do
    case File.cwd() do
      {:ok, cwd} -> cwd
      {:error, _reason} -> fallback
    end
  end

  defp child_code_paths(overlay_dir) do
    parent_paths =
      :code.get_path()
      |> Enum.map(&(&1 |> List.to_string() |> Path.expand()))
      |> Enum.uniq()
      |> Enum.filter(&File.dir?/1)

    [overlay_dir | parent_paths]
    |> Enum.uniq()
    |> Enum.map(&String.to_charlist/1)
  end

  defp snapshot_app_envs(sentinel) do
    for app <- all_env_apps() do
      entries =
        for {k, v} <- Application.get_all_env(app), is_atom(k) do
          {k, encode_with_sentinel(v, sentinel)}
        end

      {app, entries}
    end
  end

  defp all_env_apps do
    loaded = Enum.map(Application.loaded_applications(), &elem(&1, 0))
    configured = configured_env_apps()
    Enum.uniq(loaded ++ configured)
  end

  defp configured_env_apps do
    :ets.select(:ac_tab, [{{{:env, :"$1", :_}, :_}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  defp portable_compiler_options do
    Code.compiler_options()
    |> Map.delete(:tracers)
    |> Map.put(:ignore_module_conflict, true)
    |> Enum.reduce([], fn {k, v}, acc ->
      case encode_strict(v) do
        {:ok, ev} -> [{k, ev} | acc]
        :error -> acc
      end
    end)
  end

  defp encode_with_sentinel(%Regex{} = regex, _sentinel),
    do: {:"$helyx_regex", Regex.source(regex), Regex.opts(regex)}

  defp encode_with_sentinel(t, _sentinel)
       when is_atom(t) or is_number(t) or is_binary(t) or is_bitstring(t),
       do: t

  defp encode_with_sentinel(f, sentinel) when is_function(f) do
    if Function.info(f, :type) == {:type, :external}, do: f, else: sentinel
  end

  defp encode_with_sentinel([], _sentinel), do: []

  defp encode_with_sentinel([h | t], sentinel),
    do: [encode_with_sentinel(h, sentinel) | encode_with_sentinel(t, sentinel)]

  defp encode_with_sentinel(t, sentinel) when is_tuple(t) do
    t |> Tuple.to_list() |> Enum.map(&encode_with_sentinel(&1, sentinel)) |> List.to_tuple()
  end

  defp encode_with_sentinel(t, sentinel) when is_map(t) do
    t
    |> Map.to_list()
    |> Map.new(fn {k, v} ->
      {encode_with_sentinel(k, sentinel), encode_with_sentinel(v, sentinel)}
    end)
  end

  defp encode_with_sentinel(_other, sentinel), do: sentinel

  defp encode_strict(t)
       when is_atom(t) or is_number(t) or is_binary(t) or is_bitstring(t),
       do: {:ok, t}

  defp encode_strict(f) when is_function(f) do
    if Function.info(f, :type) == {:type, :external}, do: {:ok, f}, else: :error
  end

  defp encode_strict([]), do: {:ok, []}

  defp encode_strict([h | t]) do
    with {:ok, eh} <- encode_strict(h),
         {:ok, et} <- encode_strict(t) do
      {:ok, [eh | et]}
    end
  end

  defp encode_strict(t) when is_tuple(t) do
    with {:ok, list} <- encode_strict(Tuple.to_list(t)) do
      {:ok, List.to_tuple(list)}
    end
  end

  defp encode_strict(t) when is_map(t) do
    t
    |> Map.to_list()
    |> Enum.reduce_while({:ok, []}, fn {k, v}, {:ok, acc} ->
      with {:ok, ek} <- encode_strict(k),
           {:ok, ev} <- encode_strict(v) do
        {:cont, {:ok, [{ek, ev} | acc]}}
      else
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      :error -> :error
    end
  end

  defp encode_strict(_other), do: :error

  defp current_mix(sentinel) do
    if Code.ensure_loaded?(Mix) and Process.whereis(Mix.State) != nil do
      {Mix.env(), current_mix_project(sentinel)}
    else
      {nil, nil}
    end
  end

  defp current_mix_project(sentinel) do
    case Mix.Project.get() do
      nil ->
        nil

      _mod ->
        cfg =
          for {k, v} <- Mix.Project.config(), is_atom(k) do
            {k, encode_with_sentinel(v, sentinel)}
          end

        {cfg, Mix.Project.project_file() || "mix.exs"}
    end
  end
end
