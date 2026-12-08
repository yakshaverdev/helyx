defmodule Helyx.Test.UnsavedSession do
  @moduledoc false
  # Stops the saving of a session with a store: puts the SQLite connection into
  # `query_only` mode so the next write fails and the session stops persisting.
  # Restores write mode before returning.

  alias Helyx.{Session, Store}
  alias Helyx.Test.Events

  def stop_saving(%Session{} = session) do
    pid = Session.pid(session)

    %{save: {:saving, %Store{store: store}}, model: %{provider: provider} = model} =
      :sys.get_state(pid)

    original = Helyx.ModelRef.to_string(model)
    :ok = Store.execute(store, "PRAGMA query_only = ON")

    try do
      :ok = Session.set_model(session, "#{provider}/unsaved")

      Events.wait_until(
        fn -> match?({:stopped, _}, :sys.get_state(pid).save) end,
        Events.wait_ms(),
        "the session to stop saving"
      )

      # A switch with persistence off changes only the session's model.
      :ok = Session.set_model(session, original)
    after
      :ok = Store.execute(store, "PRAGMA query_only = OFF")
    end
  end
end
