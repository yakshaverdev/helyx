defmodule Helyx.Hub.RecordFeedTest do
  # Bounds and state transitions of `Helyx.Hub.RecordFeed` (`docs/features/live-records.md`).
  use ExUnit.Case, async: true

  alias Helyx.Hub
  alias Helyx.Hub.{Live, RecordFeed}
  alias Helyx.Provider.Fake
  alias Helyx.Test.Events
  alias Helyx.Transport.WebSocket.Bounds

  @moduletag :tmp_dir

  defmodule FailingStore do
    @moduledoc false
    def record(_db, _session_id), do: {:error, :failed}
  end

  defp serve_subscribed(%{tmp_dir: dir}) do
    core = :"core_#{System.unique_integer([:positive])}"
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    for path <- [dir, data], do: File.chmod!(path, 0o700)
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}, id: :core)

    path = Path.join(dir, "hub.db")
    opts = [core: core, default_owner: "owner", path: path, server_token: fn -> "token" end]
    hub = start_supervised!(Supervisor.child_spec({Hub, opts}, id: :hub))
    {:ok, session} = Helyx.Sessions.start(core, cwd: File.cwd!(), model: "fake/echo")

    Events.wait_until(fn ->
      s = :sys.get_state(hub)
      match?({:ok, _}, s.store.record(s.db, session.id)) and Live.running?(s, session.id)
    end)

    state = :sys.get_state(hub)
    user = state.default_owner_id
    parent = self()
    slow = spawn(fn -> loop(parent) end)
    on_exit(fn -> Process.exit(slow, :kill) end)
    {:ok, state} = RecordFeed.subscribe(state, user, slow)
    %{state: state, user: user, session: session, slow: slow}
  end

  # `:hold` pauses reading without draining the mailbox so outbound messages queue up.
  defp loop(parent) do
    receive do
      :hold ->
        send(parent, :held)

        receive do
          :go -> send(parent, :resumed)
        end

      {:record_change, change} ->
        send(parent, {:change, change})

      {:records_full, records, more} ->
        send(parent, {:full, records, more})
    end

    loop(parent)
  end

  defp sub_state(state), do: state.records |> Map.values() |> hd()

  test "the numbers match bounds.json" do
    assert RecordFeed.page() == Bounds.get("record_page")
    assert RecordFeed.max_live() == Bounds.get("record_live")
    assert RecordFeed.max_pending() == Bounds.get("record_pending")
    assert RecordFeed.max_subscribers() == Bounds.get("record_subscribers")
    assert RecordFeed.max_reply() == RecordFeed.page() + RecordFeed.max_live()
  end

  test "asks replace on sync, clear when empty, and failed store read drops subscribers" do
    state = RecordFeed.init(%{store: Helyx.Hub.RecordFeedTest.FailingStore, db: :db})

    state = state |> RecordFeed.ask("s1", "a1") |> RecordFeed.set_asks("s1", ["a2"])
    assert Map.get(state.asks, "s1") == MapSet.new(["a2"])

    state = RecordFeed.set_asks(state, "s1", [])
    refute Map.has_key?(state.asks, "s1")

    {:ok, state} = RecordFeed.subscribe(state, "u1", self())
    state = RecordFeed.changed(state, "s1", "changed")
    assert %{dropped: true} = sub_state(state)
  end

  test "burst coalesces to newest row and silent rows are omitted from full lists", context do
    %{state: state, user: user, session: session, slow: slow} = serve_subscribed(context)
    send(slow, :hold)
    assert_receive :held

    state = Enum.reduce(1..50, state, fn _, s -> RecordFeed.changed(s, session.id, "changed") end)
    assert map_size(sub_state(state).pending) == 1

    # Flushed change reads the latest row on repair, not the stale snapshot from enqueue time.
    :ok = state.store.touch_record(state.db, session.id, 10_000, "newest prompt", :infinity)
    send(slow, :go)
    assert_receive :resumed
    assert_receive {:change, %{"record" => %{"prompt" => ""}}}

    state = RecordFeed.repaired(state)
    assert_receive {:change, %{"record" => %{"prompt" => "newest prompt"}}}
    assert %{pending: pending, dropped: false} = sub_state(state)
    assert map_size(pending) == 0

    # A silent row is excluded from list, refresh, and repair full lists.
    state = RecordFeed.silent(state, session.id)
    assert {:ok, rows, _more} = RecordFeed.list(state, user)
    refute Enum.any?(rows, &(&1["session"] == session.id))

    state = RecordFeed.refresh(state, user)
    assert_receive {:full, refreshed, _more}
    refute Enum.any?(refreshed, &(&1["session"] == session.id))

    _state = state |> RecordFeed.failed() |> RecordFeed.repaired()
    assert_receive {:full, resent, _more}
    refute Enum.any?(resent, &(&1["session"] == session.id))
  end

  test "a subscriber past the pending bound gets a full list on repair", context do
    %{state: state, session: session, slow: slow} = serve_subscribed(context)
    {:ok, base} = state.store.record(state.db, session.id)

    for n <- 1..300 do
      row = %{base | session_id: "r#{n}", active_at: n, created_at: n}
      :ok = state.store.put_record(state.db, row, :none, :infinity)
    end

    send(slow, :hold)
    assert_receive :held

    state = Enum.reduce(1..300, state, fn n, s -> RecordFeed.changed(s, "r#{n}", "changed") end)
    assert %{dropped: true, pending: pending} = sub_state(state)
    assert map_size(pending) == 0

    send(slow, :go)
    assert_receive :resumed
    assert_receive {:change, _}

    state = RecordFeed.repaired(state)
    assert %{dropped: false} = sub_state(state)
    assert_receive {:full, records, true}
    assert length(records) == RecordFeed.page()
    assert Enum.any?(records, &(&1["session"] == session.id))
  end
end
