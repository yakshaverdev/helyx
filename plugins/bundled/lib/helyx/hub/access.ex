defmodule Helyx.Hub.Access do
  @moduledoc false

  @behaviour Helyx.Transport.WebSocket.Authority

  alias Helyx.Hub
  alias Helyx.Hub.{Params, Saved}

  # 6s wire deadline minus 500ms reply margin so writes commit before timeout or not at all.
  @run_ms 6_000 - 500

  @read_ops ~w(subscribe history session.aside session.handoff checkpoints.list checkpoints.diff)
  @text_ops ~w(prompt steer follow_up)
  @write_ops ~w(abort set_model set_mode compact answer stop)
  @param_ops Params.ops()
  @bad_params {:error, "bad_params", "a param is missing, of the wrong type, or unknown"}

  @impl true
  def hello(arg, %{nonce: nonce, token: token_id, proof: proof, connection: connection}) do
    case Hub.call(arg.hub, {:hello, token_id, connection}) do
      {:ok, found} ->
        with {:ok, key} <- key(found),
             true <- proof?(key, nonce, proof),
             do: {:ok, Map.take(found, [:user, :token])},
             else: (_ -> :error)

      :error ->
        # Dummy HMAC prevents timing oracle for unknown token IDs.
        _ = proof?(:crypto.strong_rand_bytes(32), nonce, proof)
        :error

      {:error, :busy} ->
        {:error, :busy}
    end
  end

  @impl true
  def paired(arg, _kind, _name, connection) do
    case Hub.call(arg.hub, {:paired, connection}) do
      {:ok, auth} -> {:ok, auth}
      {:error, _passing} -> {:error, :busy}
    end
  end

  defp key(%{key: key}), do: {:ok, key}

  defp key(%{server_token: token}) do
    case token.() do
      text when is_binary(text) and text != "" -> {:ok, :crypto.hash(:sha256, text)}
      _ -> :error
    end
  end

  defp proof?(key, nonce, proof) do
    expected = Base.encode64(:crypto.mac(:hmac, :sha256, key, nonce))
    is_binary(proof) and Plug.Crypto.secure_compare(expected, proof)
  end

  @impl true
  def check(arg, auth, op, params)
      when op in ~w(sessions.live providers.list worktrees.list worktrees.remove
                    git.diff git.commit git.push voice.transcribe sessions.search
                    voice.synthesize files.tree files.read),
      do: passed(Hub.call(arg.hub, {:credential, auth}), params)

  def check(arg, auth, op, params)
      when op in ~w(push.register push.unregister mobile.manifest mobile.health),
      do: passed(Hub.call(arg.hub, {:operator, auth}), params)

  def check(arg, auth, "start", %{"cwd" => cwd} = params),
    do: passed(Hub.call(arg.hub, {:start, auth, byte_size(cwd)}), params)

  def check(arg, auth, "resume", %{"id" => id} = params),
    do:
      passed(Hub.call(arg.hub, {:resume, auth, id, exists?(arg, id), running?(arg, id)}), params)

  def check(arg, auth, "resume", %{"cwd" => cwd}) do
    case Saved.newest(arg, auth, cwd) do
      {:ok, id} -> {:ok, %{"id" => id}}
      other -> refused(other)
    end
  end

  def check(arg, auth, op, %{"session" => id} = params) when op in @read_ops,
    do: passed(Hub.call(arg.hub, {:session, auth, :read, id, exists?(arg, id), nil}), params)

  def check(arg, auth, op, %{"session" => id, "text" => text} = params) when op in @text_ops,
    do:
      passed(
        Hub.call(
          arg.hub,
          {:session, auth, :write, id, exists?(arg, id), {:touch, Params.cut(text)}}
        ),
        params
      )

  # A restore writes the folder of the session, not the session process.
  def check(arg, auth, "checkpoints.restore", %{"session" => id} = params),
    do: passed(Hub.call(arg.hub, {:session, auth, :write, id, exists?(arg, id), nil}), params)

  def check(arg, auth, op, %{"session" => id} = params) when op in @write_ops,
    do: passed(Hub.call(arg.hub, {:session, auth, :write, id, running?(arg, id), nil}), params)

  @impl true
  def load(arg, auth, op, %{"session" => id}) when op in @text_ops do
    if running?(arg, id) do
      :ok
    else
      case resume(arg, auth, id) do
        {:ok, _session} -> :ok
        {:close, 4403} = close -> close
        {:error, reason} -> load_error(reason)
      end
    end
  end

  def load(_arg, _auth, _op, _params), do: :ok

  @doc false
  @spec resume(map(), map(), String.t()) ::
          {:ok, Helyx.Session.t()} | {:error, term()} | {:close, 4403}
  def resume(arg, auth, id) do
    if running?(arg, id) do
      resume_check(arg, auth, id)
    else
      load_stopped(arg, auth, id)
    end
  end

  # Re-check running? on cap hit so concurrent loads of one session share a single slot.
  defp load_stopped(arg, auth, id) do
    case check(arg, auth, "resume", %{"id" => id}) do
      {:ok, _params} ->
        resume_core(arg, auth, id)

      {:error, "too_many_sessions"} = error ->
        if running?(arg, id), do: resume_check(arg, auth, id), else: error

      {:error, code} ->
        {:error, code_atom(code)}

      {:close, 4403} = close ->
        close
    end
  end

  defp resume_check(arg, auth, id) do
    case check(arg, auth, "resume", %{"id" => id}) do
      {:ok, _params} -> resume_core(arg, auth, id)
      {:error, code} -> {:error, code_atom(code)}
      {:close, 4403} = close -> close
    end
  end

  defp resume_core(arg, auth, id) do
    case Helyx.Sessions.resume(arg.core, id: id, permission_mode: :supervised) do
      {:ok, session, origin} ->
        bind(arg, auth, id, session, origin)

      {:error, reason} ->
        give_back(arg)
        {:error, resume_error(reason)}
    end
  end

  # Stop only if we started the process; an attached loader leaves an existing process running.
  defp bind(arg, auth, id, session, origin) do
    case hub_call(arg.hub, {:resumed, auth, id, Helyx.Session.pid(session)}) do
      :ok ->
        {:ok, session}

      other ->
        if origin == :started, do: Helyx.Sessions.stop(session)
        give_back(arg)
        {:error, hub_error(other)}
    end
  end

  defp hub_call(hub, request) do
    Hub.call(hub, request)
  catch
    :exit, _reason -> {:error, :timeout}
  end

  defp give_back(arg) do
    _ = hub_call(arg.hub, :release)
    :ok
  end

  defp hub_error(:revoked), do: :revoked
  defp hub_error({:error, code}), do: code
  defp hub_error(_other), do: :timeout

  defp code_atom("session_not_found"), do: :session_not_found
  defp code_atom("not_found"), do: :not_found
  defp code_atom("forbidden"), do: :forbidden
  defp code_atom("too_many_sessions"), do: :too_many_sessions
  defp code_atom("busy"), do: :busy
  defp code_atom("timeout"), do: :timeout
  defp code_atom(_other), do: :failed

  defp resume_error(reason) when reason in [:not_found, :invalid_id], do: :session_not_found
  defp resume_error(reason), do: reason

  defp load_error(:revoked), do: {:close, 4403}

  defp load_error(reason) when reason in [:session_not_found, :not_found, :invalid_id],
    do: {:error, "session_not_found"}

  defp load_error(reason) when reason in [:forbidden, :busy, :timeout],
    do: {:error, Atom.to_string(reason)}

  defp load_error(_reason), do: {:error, "failed"}

  defp running?(arg, id), do: session_pid(arg, id) != nil

  @doc false
  def exists?(arg, id), do: running?(arg, id) or found(arg, id) != nil

  @doc false
  def found?(arg, id), do: found(arg, id) != nil

  defp session_pid(arg, id), do: Helyx.Session.pid(%Helyx.Session{id: id, core: arg.core})

  defp found(%{dir: nil} = arg, id), do: checked(live(arg, id))
  defp found(arg, id), do: checked(stored(arg.core, arg.dir, id) || running(arg, id))

  defp stored(core, dir, id) do
    result =
      case Helyx.Core.store(core) do
        nil ->
          with {:ok, found} <- Helyx.Store.with_db(dir, &Helyx.Store.find(&1, id)), do: found

        store ->
          try do
            Helyx.Store.find(store, id)
          catch
            :exit, _ -> {:error, :not_found}
          end
      end

    case result do
      {:ok, %{cwd: cwd, model: model, parent: parent}} ->
        %{cwd: cwd, model: model, parent: parent}

      _ ->
        nil
    end
  end

  defp running(arg, id), do: if(running?(arg, id), do: live(arg, id))

  defp live(arg, id) do
    Enum.find_value(Helyx.Sessions.list_live(arg.core), fn
      %{id: ^id, cwd: cwd, model: model, parent: parent} ->
        %{cwd: cwd, model: model, parent: parent}

      _ ->
        nil
    end)
  end

  defp checked(%{cwd: cwd, model: model} = found) do
    if Params.record_fields?(cwd, model), do: found
  end

  defp checked(nil), do: nil

  defp passed(:ok, params), do: {:ok, params}
  defp passed(other, _params), do: refused(other)

  defp refused(:revoked), do: {:close, 4403}
  defp refused({:error, code}), do: {:error, Atom.to_string(code)}

  @impl true
  def run(arg, auth, "hub.me", params) when map_size(params) == 0 do
    case Hub.call(arg.hub, {:me, auth}) do
      {:ok, user} -> {:ok, %{"user" => %{"id" => user.id, "name" => user.name}}}
      other -> error(other)
    end
  end

  def run(arg, auth, "hub.tokens.list", params) when map_size(params) == 0 do
    case Hub.call(arg.hub, {:tokens, auth}) do
      {:ok, tokens} -> {:ok, %{"tokens" => Enum.map(tokens, &token/1)}}
      other -> error(other)
    end
  end

  # Revoking the connection's own token closes it before replying.
  def run(arg, auth, "hub.tokens.revoke", %{"token" => token_id} = params)
      when map_size(params) == 1 and is_binary(token_id) do
    case Hub.call(arg.hub, {:revoke, auth, token_id}) do
      :ok when token_id == auth.token -> {:close, 4403}
      :ok -> {:ok, %{}}
      other -> error(other)
    end
  end

  def run(arg, auth, "hub.projects.list", params) when map_size(params) == 0 do
    case Hub.call(arg.hub, {:projects, auth}) do
      {:ok, projects} -> {:ok, %{"projects" => Enum.map(projects, &project/1)}}
      other -> error(other)
    end
  end

  def run(arg, auth, op, params) when op in @param_ops do
    arg = Map.put(arg, :until, System.monotonic_time(:millisecond) + @run_ms)

    case Params.check(op, params) do
      {:ok, checked} -> hub_op(arg, auth, op, checked)
      :bad_params -> after_credential(arg, auth, @bad_params)
      :text_too_large -> after_credential(arg, auth, error({:error, :text_too_large}))
    end
  end

  # Check credential even on bad/unknown ops so revoked connections close immediately.
  def run(arg, auth, op, _params)
      when op in ~w(hub.me hub.tokens.list hub.tokens.revoke hub.projects.list),
      do: after_credential(arg, auth, @bad_params)

  def run(arg, auth, "sessions.saved", params) do
    case Saved.page(arg, auth, params) do
      {:ok, _page} = ok -> ok
      other -> error(other)
    end
  end

  def run(arg, auth, _op, _params),
    do: after_credential(arg, auth, {:error, "unknown_op", "unknown operation"})

  defp after_credential(arg, auth, answer) do
    case Hub.call(arg.hub, {:credential, auth}) do
      :ok -> answer
      other -> error(other)
    end
  end

  defp hub_op(arg, auth, "hub.records.get", id),
    do: record(Hub.call(arg.hub, {:record_get, auth, id, found(arg, id)}, arg.until))

  defp hub_op(arg, auth, "hub.records.update", {id, changes}),
    do: record(Hub.call(arg.hub, {:record_update, auth, id, found(arg, id), changes}, arg.until))

  defp hub_op(arg, auth, "session.organize", {id, action}),
    do: record(Hub.call(arg.hub, {:record_organize, auth, id, found(arg, id), action}, arg.until))

  defp hub_op(arg, auth, "hub.records.delete", id),
    do: empty(Hub.call(arg.hub, {:record_delete, auth, id, found(arg, id)}, arg.until))

  defp hub_op(arg, auth, "hub.records.search", filters) do
    case Hub.call(arg.hub, {:record_search, auth, filters}, arg.until) do
      {:ok, views, next} ->
        {:ok, %{"items" => Enum.map(views, &record_wire/1), "next" => next}}

      other ->
        error(other)
    end
  end

  defp hub_op(arg, auth, "hub.projects.create", fields),
    do: project_answer(Hub.call(arg.hub, {:project_create, auth, fields}, arg.until))

  defp hub_op(arg, auth, "hub.projects.update", {id, changes}),
    do: project_answer(Hub.call(arg.hub, {:project_update, auth, id, changes}, arg.until))

  defp hub_op(arg, auth, "hub.projects.delete", id),
    do: empty(Hub.call(arg.hub, {:project_delete, auth, id}, arg.until))

  defp hub_op(arg, auth, "hub.schedules.create", parsed),
    do: Helyx.Hub.Access.Schedules.create(arg, auth, parsed)

  defp hub_op(arg, auth, "hub.schedules.list", id),
    do: Helyx.Hub.Access.Schedules.list(arg, auth, id)

  defp hub_op(arg, auth, "hub.schedules.delete", id),
    do: empty(Hub.call(arg.hub, {:schedule_delete, auth, id}, arg.until))

  defp hub_op(arg, auth, "hub.subscriptions.create", parsed),
    do: Helyx.Hub.Access.Subscriptions.create(arg, auth, parsed)

  defp hub_op(arg, auth, "hub.subscriptions.list", id),
    do: Helyx.Hub.Access.Subscriptions.list(arg, auth, id)

  defp hub_op(arg, auth, "hub.subscriptions.delete", id),
    do: empty(Hub.call(arg.hub, {:subscription_delete, auth, id}, arg.until))

  defp token(token),
    do: %{"id" => token.id, "name" => token.name, "created_at" => token.created_at}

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

  @codes ~w(session_not_found forbidden too_many_records too_many_projects unknown_project
            unknown_token invalid_cwd too_many_schedules unknown_schedule text_too_large
            too_many_event_subscriptions unknown_subscription)a

  @doc false
  def error(:revoked), do: {:close, 4403}
  def error({:error, :busy}), do: {:error, "busy", "too many requests in flight"}
  def error({:error, :timeout}), do: {:error, "timeout", "the operation passed its deadline"}
  def error({:error, :name_taken}), do: @bad_params
  def error({:error, :bad_params}), do: @bad_params

  def error({:error, code}) when code in @codes,
    do: {:error, Atom.to_string(code), String.replace(Atom.to_string(code), "_", " ")}

  def error({:error, _}), do: {:error, "failed", "the operation failed"}

  @impl true
  def webhook(arg, id, request), do: Helyx.Hub.Access.Subscriptions.webhook(arg, id, request)

  # Return Hub pid so the transport monitors it and drops the subscription on restart.
  @impl true
  def records(arg, auth, pid) do
    hub = GenServer.whereis(arg.hub)

    case Hub.call(arg.hub, {:records_subscribe, auth, pid}) do
      {:ok, result} -> {:ok, result, hub}
      other -> error(other)
    end
  end

  @impl true
  def result(arg, auth, "sessions.live", _params, result),
    do: readable(arg, auth, result, "sessions")

  def result(arg, auth, "sessions.search", params, result),
    do: search_visible(arg, auth, params, result, [], 0, 1)

  def result(arg, auth, "start", params, %{"session" => id} = result) do
    start = %{
      session_id: id,
      cwd: started_cwd(arg, id, params, result),
      model: Map.get(params, "model"),
      thread_of: Map.get(params, "thread_of")
    }

    case Hub.call(arg.hub, {:started, auth, start, session_pid(arg, id)}) do
      :ok -> {:ok, result}
      other -> refused(other)
    end
  end

  def result(arg, auth, "resume", _params, %{"session" => id} = result),
    do: passed(Hub.call(arg.hub, {:resumed, auth, id, session_pid(arg, id)}), result)

  @max_search_pages 10

  # Refill a page when private matches consumed some of its slots, bounded to @max_search_pages.
  defp search_visible(arg, auth, params, result, acc, offset, page) do
    limit = Map.get(params, "limit", 20)
    size = if offset == 0, do: limit, else: 100

    with {:ok, %{"items" => items}} <- readable(arg, auth, result, "items") do
      visible = acc ++ items

      if length(visible) >= limit or length(result["items"]) < size or page >= @max_search_pages do
        {:ok, %{"items" => Enum.take(visible, limit)}}
      else
        next_search_page(arg, auth, params, visible, offset + size, page + 1)
      end
    end
  end

  defp next_search_page(arg, auth, params, visible, offset, page) do
    next = Map.put(params, "limit", 100)

    with {:ok, result} <- Helyx.Transport.WebSocket.Ops.search_page(arg.core, next, offset) do
      search_visible(arg, auth, params, result, visible, offset, page)
    end
  end

  defp readable(arg, auth, result, key) do
    lines = Map.fetch!(result, key)

    case Hub.call(arg.hub, {:readable, auth, Enum.map(lines, & &1["id"])}) do
      {:ok, ids} ->
        readable = MapSet.new(ids)
        {:ok, %{result | key => Enum.filter(lines, &(&1["id"] in readable))}}

      other ->
        refused(other)
    end
  end

  # A worktree start runs in the worktree, not in the `cwd` of the request.
  defp started_cwd(arg, id, _params, %{"worktree" => %{"path" => path}}) do
    case live(arg, id) do
      %{cwd: cwd} -> cwd
      nil -> path
    end
  end

  defp started_cwd(_arg, _id, params, _result), do: params["cwd"]

  @impl true
  def release(arg, _auth, _op, _params) do
    _ = Hub.call(arg.hub, :release)
    :ok
  end
end
