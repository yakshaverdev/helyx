defmodule Helyx.Hub.Access do
  @moduledoc false

  @behaviour Helyx.Transport.WebSocket.Authority

  alias Helyx.Hub
  alias Helyx.Hub.{Params, RecordFeed, Records, Schedules, Subscriptions}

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
  def check(_arg, :owner, level, _params) when level in [:credential, :operator], do: :ok

  def check(arg, :owner, level, %{"session" => id}) when level in [:read, :write] do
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

  def check(_arg, :owner, "resume", %{"id" => id}) do
    if Helyx.Session.Id.valid?(id), do: :ok, else: {:error, "not_found"}
  end

  def check(_arg, :owner, "fork", %{"session" => id}) do
    if Helyx.Session.Id.valid?(id), do: :ok, else: {:error, "not_found"}
  end

  def check(_arg, :owner, op, _params) when is_binary(op), do: :ok
  def check(_arg, _auth, _target, _params), do: {:error, "forbidden"}

  @impl true
  def run(arg, :owner, "hub.projects.list", params) when map_size(params) == 0 do
    case Records.projects(Hub.config!(arg.hub)) do
      {:ok, projects} -> {:ok, %{"projects" => Enum.map(projects, &project/1)}}
      other -> error(other)
    end
  end

  def run(_arg, :owner, "hub.projects.list", _params), do: @bad_params

  def run(arg, :owner, op, params) when op in @param_ops do
    until = System.monotonic_time(:millisecond) + @run_ms

    case Params.check(op, params) do
      {:ok, checked} -> hub_op(Hub.config!(arg.hub), until, op, checked)
      :bad_params -> @bad_params
      :text_too_large -> error({:error, :text_too_large})
    end
  end

  def run(_arg, :owner, _op, _params), do: {:error, "unknown_op", "unknown operation"}
  def run(_arg, _auth, _op, _params), do: {:error, "forbidden", "forbidden"}

  defp hub_op(config, until, "hub.records.get", id),
    do: record(Records.get(config, id, until))

  defp hub_op(config, until, "hub.records.update", {id, changes}),
    do: record(Records.update(config, id, changes, until))

  defp hub_op(config, until, "session.organize", {id, action}),
    do: record(Records.organize(config, id, action, until))

  defp hub_op(config, until, "hub.records.delete", id),
    do: empty(Records.delete(config, id, until))

  defp hub_op(config, until, "hub.records.search", filters) do
    case Records.search(config, filters, until) do
      {:ok, views, next} ->
        {:ok, %{"items" => Enum.map(views, &record_wire/1), "next" => next}}

      other ->
        error(other)
    end
  end

  defp hub_op(config, until, "hub.projects.create", fields),
    do: project_answer(Records.project_create(config, fields, until))

  defp hub_op(config, until, "hub.projects.update", {id, changes}),
    do: project_answer(Records.project_update(config, id, changes, until))

  defp hub_op(config, until, "hub.projects.delete", id),
    do: empty(Records.project_delete(config, id, until))

  defp hub_op(config, until, "hub.schedules.create", parsed),
    do: Helyx.Hub.Access.Schedules.create(config, parsed, until)

  defp hub_op(config, _until, "hub.schedules.list", id),
    do: Helyx.Hub.Access.Schedules.list(config, id)

  defp hub_op(config, until, "hub.schedules.delete", id),
    do: empty(Schedules.delete(config, id, until))

  defp hub_op(config, until, "hub.subscriptions.create", parsed),
    do: Helyx.Hub.Access.Subscriptions.create(config, parsed, until)

  defp hub_op(config, _until, "hub.subscriptions.list", id),
    do: Helyx.Hub.Access.Subscriptions.list(config, id)

  defp hub_op(config, until, "hub.subscriptions.delete", id),
    do: empty(Subscriptions.delete(config, id, until))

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

  defp record_wire(view), do: Records.wire(view)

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

  # Return RecordFeed pid so the transport monitors it and sends `records_end` on restart.
  @impl true
  def records(arg, :owner, pid) do
    feed = Hub.record_feed(arg.hub)

    case RecordFeed.subscribe_client(feed, pid) do
      {:ok, result, feed_pid} -> {:ok, result, feed_pid}
      other -> error(other)
    end
  end

  def records(_arg, _auth, _pid), do: {:error, "forbidden", "forbidden"}
end
