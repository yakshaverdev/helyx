defmodule Helyx.Hub.Rules do
  @moduledoc false

  alias Helyx.Hub.Params

  @max_records 10_000

  def handle({:hello, nil}, _deadline, state) do
    case state.server_token do
      nil -> :error
      token -> {:ok, %{user: state.default_owner_id, token: nil, server_token: token}}
    end
  end

  def handle({:hello, token_id}, _deadline, %{store: mod, db: db}) do
    case mod.token(db, token_id) do
      {:ok, token} -> {:ok, %{user: token.user_id, token: token.id, key: token.key}}
      {:error, :not_found} -> :error
      {:error, :failed} -> {:error, :busy}
    end
  end

  def handle({:credential, auth}, _deadline, state), do: credential(auth, state)

  # The push devices of a server get the alerts of every session, so only the default owner
  # (the server token, or a paired client) registers one.
  def handle({:operator, auth}, _deadline, state) do
    with :ok <- credential(auth, state) do
      if auth.user == state.default_owner_id, do: :ok, else: {:error, :forbidden}
    end
  end

  def handle({:me, auth}, _deadline, state) do
    with {:ok, user} <- holder(auth, state), do: {:ok, Map.take(user, [:id, :name])}
  end

  def handle({:tokens, auth}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- credential(auth, state), do: mod.tokens(db, auth.user)
  end

  def handle({:revoke, auth, token_id}, deadline, %{store: mod, db: db} = state) do
    with :ok <- credential(auth, state) do
      case mod.revoke_token(db, auth.user, token_id, deadline) do
        {:error, :not_found} -> {:error, :unknown_token}
        other -> other
      end
    end
  end

  def handle({:start, auth, cwd_bytes}, _deadline, state) do
    with :ok <- credential(auth, state) do
      if auth.user == state.default_owner_id or is_nil(cwd_bytes) or
           cwd_bytes in 1..Params.max_cwd_bytes(),
         do: :ok,
         else: {:error, :bad_params}
    end
  end

  def handle({:session, auth, kind, session_id, exists?, touch}, deadline, state) do
    with :ok <- credential(auth, state),
         {:ok, access} <- access(session_id, exists?, state),
         :ok <- allowed(kind, access, auth.user) do
      touch(session_id, touch, deadline, state)
    end
  end

  def handle({:search_scope, auth}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- credential(auth, state),
         do: mod.search_scope(db, auth.user, auth.user == state.default_owner_id)
  end

  def handle({:readable, auth, session_ids}, _deadline, %{store: mod, db: db} = state) do
    with :ok <- credential(auth, state),
         {:ok, rows} <- mod.records(db, session_ids) do
      derived = derived(state)
      {:ok, Enum.filter(session_ids, &readable?(Map.get(rows, &1, derived), auth.user))}
    end
  end

  def handle({:owner, session_id, exists?}, _deadline, state) do
    case access(session_id, exists?, state) do
      {:ok, :missing} -> {:error, :session_not_found}
      {:ok, %{owner: owner}} -> {:ok, owner}
      error -> error
    end
  end

  def handle({:actor, _session_id, nil}, _deadline, _state), do: {:error, :session_not_found}

  def handle({:actor, session_id, user}, _deadline, state) do
    with :ok <- credential(%{user: user, token: nil}, state),
         {:ok, %{owner: ^user}} <- access(session_id, true, state) do
      {:ok, user}
    else
      {:error, :failed} -> {:error, :failed}
      _ -> {:error, :session_not_found}
    end
  end

  def handle({:started, auth, start}, deadline, state) do
    with :ok <- credential(auth, state) do
      if auth.user == state.default_owner_id and is_nil(start[:thread_of]),
        do: :ok,
        else: record(auth.user, start, deadline, state)
    end
  end

  def handle(request, deadline, state), do: Helyx.Hub.Records.handle(request, deadline, state)

  # Default owner's normal starts are recorded by the feed; thread starts write directly with no cap.
  defp record(owner, start, deadline, %{store: mod, db: db} = state) do
    with {:ok, model} <- model(start.model, state.core) do
      now = System.os_time(:second)
      max = if owner == state.default_owner_id, do: :none, else: @max_records

      fields = %{
        owner: owner,
        model: model,
        prompt: "",
        active_at: now,
        created_at: now,
        parent_id: start[:thread_of],
        parent_kind: if(start[:thread_of], do: "thread")
      }

      mod.put_record(db, Map.merge(start, fields), max, deadline)
    end
  end

  defp model(nil, core) do
    {:ok, Helyx.Core.config(core, :model)}
  rescue
    ArgumentError -> {:error, :failed}
  end

  defp model(model, _core), do: {:ok, model}

  def credential(auth, state) do
    with {:ok, _user} <- holder(auth, state), do: :ok
  end

  defp holder(%{user: user, token: token}, %{store: mod, db: db}) do
    with {:ok, found} <- mod.user(db, user),
         :ok <- token_holds(mod, db, user, token) do
      {:ok, found}
    else
      {:error, :failed} -> {:error, :failed}
      _ -> :revoked
    end
  end

  defp token_holds(_mod, _db, _user, nil), do: :ok

  defp token_holds(mod, db, user, token) do
    case mod.token(db, token) do
      {:ok, %{user_id: ^user}} -> :ok
      {:ok, _} -> :error
      error -> error
    end
  end

  def max_records, do: @max_records

  # Sessions without a row default to private records owned by the default owner when `exists?` holds.
  def access(session_id, exists?, %{store: mod, db: db} = state) do
    case mod.record(db, session_id) do
      {:ok, row} -> {:ok, %{owner: row.owner, visibility: row.visibility}}
      {:error, :not_found} when exists? -> {:ok, derived(state)}
      {:error, :not_found} -> {:ok, :missing}
      error -> error
    end
  end

  defp derived(state), do: %{owner: state.default_owner_id, visibility: "private"}

  defp readable?(:missing, _user), do: false
  defp readable?(%{owner: user}, user), do: true
  defp readable?(%{visibility: visibility}, _user), do: visibility == "hub"

  def allowed(:resume, :missing, _user), do: {:error, :not_found}

  def allowed(:read, access, user),
    do: if(readable?(access, user), do: :ok, else: {:error, :session_not_found})

  def allowed(:resume, %{owner: owner}, user),
    do: if(owner == user, do: :ok, else: {:error, :not_found})

  def allowed(:write, %{owner: user}, user), do: :ok

  def allowed(:write, access, user),
    do: if(readable?(access, user), do: {:error, :forbidden}, else: {:error, :session_not_found})

  def touch(_session_id, nil, _deadline, _state), do: :ok

  def touch(session_id, {:touch, prompt}, deadline, %{store: mod, db: db}),
    do: mod.touch_record(db, session_id, System.os_time(:second), prompt, deadline)
end
