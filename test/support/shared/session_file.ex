defmodule Helyx.Test.SessionFile do
  @moduledoc false
  # Helpers for seeding and inspecting sessions in `Helyx.Store` during tests,
  # plus normal session stop.

  alias Helyx.{Session, Store}

  def store(pid) when is_pid(pid), do: pid

  def store(name) when is_atom(name) do
    store_name = Helyx.Core.store(name)
    if Process.whereis(store_name), do: store_name, else: name
  end

  def with_store(dir, fun) when is_binary(dir) and is_function(fun, 1) do
    {:ok, pid} = Store.start_link(dir: dir)

    try do
      fun.(pid)
    after
      GenServer.stop(pid)
    end
  end

  def create(core_or_store, id, cwd, model, parent \\ nil, opts \\ []) do
    Store.create_session(store(core_or_store), id, cwd, model, parent, opts)
  end

  def append_message(%Store{} = handle, message, opts \\ []) do
    message = %{
      message
      | id: message.id || Helyx.Session.Id.new(),
        origin: origin(message)
    }

    {:ok, handle} = Store.append_message(handle, message, opts)
    handle
  end

  def append_resume_id(%Store{} = handle, provider_id, id) do
    {:ok, handle} = Store.append_resume_id(handle, provider_id, id)
    handle
  end

  def entries(core_or_store, session_id) do
    {:ok, rows} = Store.list_entries(store(core_or_store), session_id: session_id)
    Enum.map(rows, & &1.payload)
  end

  def resume(dir, cwd, opts \\ [])

  def resume(dir, cwd, opts) when is_binary(dir) do
    with_store(dir, &resume(&1, cwd, opts))
  end

  def resume(core_or_store, cwd, opts) do
    s = store(core_or_store)
    with {:ok, id, cwd} <- Store.pick(s, cwd, opts), do: Store.load_session(s, id, cwd)
  end

  defp origin(%{role: :user, origin: nil}), do: %{kind: :user, id: nil}
  defp origin(message), do: message.origin

  # Stops the session normally.
  def stop(%Session{} = session) do
    pid = Session.pid(session)
    :ok = GenServer.stop(pid)
    :ok
  end
end
