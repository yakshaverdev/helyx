defmodule Helyx.Session.Server.TurnInactivityTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.Idle
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Session}
  alias Helyx.Session.Server.{Flow, IdleStop}

  @moduletag :tmp_dir

  defmodule SilentProvider do
    @moduledoc false
    @behaviour Helyx.Provider

    @impl true
    def id, do: "silent"

    @impl true
    def init(model, _tools, opts) do
      if notify = Keyword.get(opts, :notify), do: send(notify, {:provider_pid, self()})
      {:ok, %{model: model, turn_id: nil}}
    end

    @impl true
    def request({:turn, id, _context}, from, state),
      do: {:ok, [{:reply, from, :ok}], %{state | turn_id: id}}

    def request(:close, from, state), do: {:ok, [{:reply, from, :ok}], state}
    def request(_request, from, state), do: {:ok, [{:reply, from, :ok}], state}

    @impl true
    def info({:delta, text}, %{turn_id: id} = state),
      do: {:ok, [{:event, id, {:text_delta, text}}], state}

    def info(:done, %{turn_id: id} = state) do
      done = {:done, %{stop_reason: :end_turn, usage: %{}}}
      {:ok, [{:event, id, done}], state}
    end

    def info(_message, state), do: {:ok, [], state}
  end

  test "terminates an unattended silent turn and allows idle unload", %{tmp_dir: dir} do
    core =
      start_core([SilentProvider],
        sessions_dir: dir,
        turn_inactivity_ms: 120,
        idle_stop_ms: 80
      )

    {:ok, session} = start(core, model: "silent/hang", provider_opts: [notify: self()])
    {session_pid, session_ref} = monitor(session)

    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()
    provider_ref = Process.monitor(provider_pid)

    assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid,
                    {:shutdown, :turn_inactivity_timeout}},
                   wait_ms()

    assert_receive {:DOWN, ^session_ref, :process, ^session_pid, {:shutdown, :idle}}, wait_ms()
    assert Helyx.Sessions.list_live(core) == []

    assert {:ok, resumed, _origin} = Helyx.Sessions.resume(core, id: session.id)
    {:ok, snapshot, _ref} = Session.subscribe(resumed)
    assert snapshot.turn == nil
  end

  test "streaming activity resets the inactivity timer so an active unattended turn finishes",
       %{tmp_dir: dir} do
    core = start_core([SilentProvider], sessions_dir: dir, turn_inactivity_ms: 5_000)
    {:ok, session} = start(core, model: "silent/drip", provider_opts: [notify: self()])

    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()

    wait_until(fn -> inactivity_timer(session) != nil end, wait_ms(), "timer to arm")
    ref1 = inactivity_timer(session)

    send(provider_pid, {:delta, "hi "})

    wait_until(
      fn -> (ref = inactivity_timer(session)) != nil and ref != ref1 end,
      wait_ms(),
      "timer to reset on first delta"
    )

    ref2 = inactivity_timer(session)
    send(provider_pid, {:delta, "there"})

    wait_until(
      fn -> (ref = inactivity_timer(session)) != nil and ref != ref2 end,
      wait_ms(),
      "timer to reset on second delta"
    )

    send(provider_pid, :done)

    wait_until(
      fn ->
        match?(%Flow.Idle{}, state(session).phase) and length(state(session).transcript) == 2
      end,
      wait_ms(),
      "active unattended turn to finish"
    )

    assert inactivity_timer(session) == nil
    assert [_, %{content: [%{text: "hi there"}]}] = state(session).transcript
  end

  test "does not kill a turn while a live subscriber is watching, and arms once unsubscribed" do
    core = start_core([SilentProvider], turn_inactivity_ms: 100)
    {:ok, session} = start(core, model: "silent/hang", provider_opts: [notify: self()])
    watcher = watch(session)

    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()
    provider_ref = Process.monitor(provider_pid)

    Process.sleep(220)
    assert Process.alive?(provider_pid)
    assert inactivity_timer(session) == nil

    # Once unattended, the timer arms and ends the hung turn cleanly.
    unwatch(watcher, session)

    assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid,
                    {:shutdown, :turn_inactivity_timeout}},
                   wait_ms()

    wait_until(
      fn -> match?(%Flow.Idle{provider: :none}, state(session).phase) end,
      wait_ms(),
      "session to return to idle"
    )
  end

  test "does not arm the inactivity timer while an ask is open" do
    core = start_core([Helyx.Test.Provider, Helyx.Test.Tool.Ask], turn_inactivity_ms: 100)
    {:ok, session} = start(core, model: "test/ask")
    watcher = watch(session, answers: true)

    :ok = Session.prompt(session, "go")
    assert %Event{data: %{ask_id: ask_id}} = List.last(collect_until(:ask))

    # Even if the subscriber disconnects while an ask is open, the turn waits.
    unwatch(watcher, session)
    Process.sleep(220)
    assert match?(%Flow.Live{}, state(session).phase)
    assert inactivity_timer(session) == nil

    watcher = watch(session, answers: true)
    :ok = Session.answer(session, ask_id, %{"q" => "ok"})
    assert [%{outcome: :done}] = of_type(collect_until(:turn_end), :turn_end)
    send(watcher, :stop)
  end

  test "validates the :turn_inactivity_ms Core option" do
    core = start_core([Helyx.Test.Provider], turn_inactivity_ms: nil)
    assert Helyx.Core.config(core, :turn_inactivity_ms) == nil

    for bad <- [0, -1, 1.5, "100", :never, IdleStop.max_ms() + 1] do
      assert {:error, {:invalid_option, :turn_inactivity_ms}} =
               Helyx.Core.start_link(
                 name: :"core_#{System.unique_integer([:positive])}",
                 plugins: [Helyx.Test.Provider],
                 turn_inactivity_ms: bad
               )
    end
  end

  defp inactivity_timer(session) do
    case state(session).phase do
      %Flow.Live{inactivity: ref} -> ref
      _ -> nil
    end
  end
end
