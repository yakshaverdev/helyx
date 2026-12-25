defmodule Helyx.Hub.Access do
  @moduledoc false

  @behaviour Helyx.Transport.WebSocket.Authority

  alias Helyx.Hub
  alias Helyx.Hub.Params
  alias Helyx.Transport.WebSocket.Ops

  # 6s wire deadline minus 500ms reply margin so writes commit before timeout or not at all.
  @run_ms 6_000 - 500

  @param_ops Params.ops()
  @bad_params {:error, "bad_params", "a param is missing, of the wrong type, or unknown"}

  @impl true
  def hello(arg, %{nonce: nonce, token: nil, proof: proof}) do
    with {:ok, key} <- server_key(arg.server_token),
         true <- proof?(key, nonce, proof) do
      {:ok, :owner}
    else
      _ ->
        _ = proof?(:crypto.strong_rand_bytes(32), nonce, proof)
        :error
    end
  end

  # Single-owner Hub rejects non-nil `hello.token` (reserved for product authorities).
  def hello(_arg, %{nonce: nonce, proof: proof}) do
    _ = proof?(:crypto.strong_rand_bytes(32), nonce, proof)
    :error
  end

  @impl true
  def paired(_arg, _kind, _name, _connection), do: {:ok, :owner}

  defp server_key(fun) when is_function(fun, 0) do
    case fun.() do
      text when is_binary(text) and text != "" -> {:ok, :crypto.hash(:sha256, text)}
      _ -> :error
    end
  end

  defp server_key(_nil), do: :error

  defp proof?(key, nonce, proof) do
    expected = Base.encode64(:crypto.mac(:hmac, :sha256, key, nonce))
    is_binary(proof) and Plug.Crypto.secure_compare(expected, proof)
  end

  @impl true
  def access(_arg, :owner, level, _params) when level in [:credential, :operator], do: :ok

  def access(arg, :owner, level, %{"session" => id}) when level in [:read, :write] do
    if Helyx.Session.pid(%Helyx.Session{id: id, core: arg.core}) != nil do
      :ok
    else
      case Hub.exists?(arg.hub, id) do
        {:ok, true} -> :ok
        {:ok, false} -> {:error, "session_not_found"}
        other -> refused(other)
      end
    end
  end

  def access(_arg, _auth, _level, _params), do: {:error, "forbidden"}

  @impl true
  def check(_arg, :owner, "resume", %{"id" => id} = params) do
    if Helyx.Session.Id.valid?(id), do: {:ok, params}, else: {:error, "not_found"}
  end

  def check(_arg, :owner, _op, params), do: {:ok, params}
  def check(_arg, _auth, _op, _params), do: {:error, "forbidden"}

  @impl true
  def run(arg, :owner, "hub.projects.list", params) when map_size(params) == 0 do
    case Hub.call(arg.hub, :projects) do
      {:ok, projects} -> {:ok, %{"projects" => Enum.map(projects, &project/1)}}
      other -> error(other)
    end
  end

  def run(_arg, :owner, "hub.projects.list", _params), do: @bad_params

  def run(arg, :owner, op, params) when op in @param_ops do
    arg = Map.put(arg, :until, System.monotonic_time(:millisecond) + @run_ms)

    case Params.check(op, params) do
      {:ok, checked} -> hub_op(arg, op, checked)
      :bad_params -> @bad_params
      :text_too_large -> error({:error, :text_too_large})
    end
  end

  def run(arg, :owner, "sessions.search", params),
    do: Ops.scoped_search(arg.core, params, :all)

  def run(arg, :owner, "sessions.saved", params),
    do: Ops.saved(arg.core, params)

  def run(_arg, :owner, _op, _params), do: {:error, "unknown_op", "unknown operation"}
  def run(_arg, _auth, _op, _params), do: {:error, "forbidden", "forbidden"}

  defp hub_op(arg, "hub.records.get", id),
    do: record(Hub.call(arg.hub, {:record_get, id}, arg.until))

  defp hub_op(arg, "hub.records.update", {id, changes}),
    do: record(Hub.call(arg.hub, {:record_update, id, changes}, arg.until))

  defp hub_op(arg, "session.organize", {id, action}),
    do: record(Hub.call(arg.hub, {:record_organize, id, action}, arg.until))

  defp hub_op(arg, "hub.records.delete", id),
    do: empty(Hub.call(arg.hub, {:record_delete, id}, arg.until))

  defp hub_op(arg, "hub.records.search", filters) do
    case Hub.call(arg.hub, {:record_search, filters}, arg.until) do
      {:ok, views, next} ->
        {:ok, %{"items" => Enum.map(views, &record_wire/1), "next" => next}}

      other ->
        error(other)
    end
  end

  defp hub_op(arg, "hub.projects.create", fields),
    do: project_answer(Hub.call(arg.hub, {:project_create, fields}, arg.until))

  defp hub_op(arg, "hub.projects.update", {id, changes}),
    do: project_answer(Hub.call(arg.hub, {:project_update, id, changes}, arg.until))

  defp hub_op(arg, "hub.projects.delete", id),
    do: empty(Hub.call(arg.hub, {:project_delete, id}, arg.until))

  defp hub_op(arg, "hub.schedules.create", parsed),
    do: Helyx.Hub.Access.Schedules.create(arg, parsed)

  defp hub_op(arg, "hub.schedules.list", id),
    do: Helyx.Hub.Access.Schedules.list(arg, id)

  defp hub_op(arg, "hub.schedules.delete", id),
    do: empty(Hub.call(arg.hub, {:schedule_delete, id}, arg.until))

  defp hub_op(arg, "hub.subscriptions.create", parsed),
    do: Helyx.Hub.Access.Subscriptions.create(arg, parsed)

  defp hub_op(arg, "hub.subscriptions.list", id),
    do: Helyx.Hub.Access.Subscriptions.list(arg, id)

  defp hub_op(arg, "hub.subscriptions.delete", id),
    do: empty(Hub.call(arg.hub, {:subscription_delete, id}, arg.until))

  defp record({:ok, view}), do: {:ok, %{"record" => record_wire(view)}}
  defp record(other), do: error(other)

  defp empty(:ok), do: {:ok, %{}}
  defp empty(other), do: error(other)

  defp project_answer({:ok, project}), do: {:ok, %{"project" => project(project)}}
  defp project_answer(other), do: error(other)

  @doc false
  def wire(map), do: Map.new(map, fn {key, value} -> {Atom.to_string(key), value} end)

  defp project(p),
    do: %{"id" => p.id, "name" => p.name, "icon" => p.icon, "created_at" => p.created_at}

  defp record_wire(view), do: Helyx.Hub.Records.wire(view)

  @codes ~w(session_not_found forbidden too_many_projects unknown_project
            invalid_cwd too_many_schedules unknown_schedule text_too_large
            too_many_event_subscriptions unknown_subscription)a

  @doc false
  def error({:error, :busy}), do: {:error, "busy", "too many requests in flight"}
  def error({:error, :timeout}), do: {:error, "timeout", "the operation passed its deadline"}
  def error({:error, :name_taken}), do: @bad_params
  def error({:error, :bad_params}), do: @bad_params

  def error({:error, code}) when code in @codes,
    do: {:error, Atom.to_string(code), String.replace(Atom.to_string(code), "_", " ")}

  def error({:error, _}), do: {:error, "failed", "the operation failed"}

  defp refused({:error, code}), do: {:error, Atom.to_string(code)}

  @impl true
  def webhook(arg, id, request), do: Helyx.Hub.Access.Subscriptions.webhook(arg, id, request)

  # Return Hub pid so the transport monitors it and drops the subscription on restart.
  @impl true
  def records(arg, :owner, pid) do
    hub = GenServer.whereis(arg.hub)

    case Hub.call(arg.hub, {:records_subscribe, pid}) do
      {:ok, result} -> {:ok, result, hub}
      other -> error(other)
    end
  end

  def records(_arg, _auth, _pid), do: {:error, "forbidden", "forbidden"}

  @impl true
  def result(_arg, _auth, _op, _params, result), do: {:ok, result}

  @impl true
  def release(_arg, _auth, _op, _params), do: :ok
end
