defmodule Helyx.Session.Server.TurnInactivityTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.Idle, only: [monitor: 1, start: 2, watch: 1, watch: 2]
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Message, Session}
  alias Helyx.Session.Server.IdleStop
  alias Helyx.Test.{SummaryPlugin, SummaryProvider}

  @moduletag :tmp_dir

  defmodule SilentProvider do
    @moduledoc false
    @behaviour Helyx.Provider

    @impl true
    def id, do: "silent"

    @impl true
    def init(model, _tools, opts) do
      {:ok, %{model: model, turn_id: nil, notify: Keyword.get(opts, :notify)}}
    end

    @impl true
    def request({:turn, id, _context}, from, state) do
      if state.notify, do: send(state.notify, {:provider_pid, self()})
      {:ok, [{:reply, from, :ok}], %{state | turn_id: id}}
    end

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

  defmodule DripSummaryProvider do
    @moduledoc false
    @behaviour Helyx.Provider
    @behaviour Helyx.Provider.Loop

    @done {:done, %{stop_reason: :end_turn, usage: nil}}

    @impl Helyx.Provider
    def id, do: "drip"

    @impl Helyx.Provider
    def init(model, _tools, opts) do
      {:ok, %{Helyx.Provider.Loop.new(__MODULE__, model, opts) | opts: opts}}
    end

    @impl Helyx.Provider
    defdelegate request(request, from, state), to: Helyx.Provider.Loop

    @impl Helyx.Provider
    def info(message, state), do: Helyx.Provider.Loop.info(message, state)

    @impl Helyx.Provider.Loop
    def stream(_model, %Helyx.Context{system: "SUMMARIZE", messages: [message]}, opts) do
      case Message.text(message) do
        "drip" ->
          notify = Keyword.fetch!(opts, :notify)

          stream =
            Stream.resource(
              fn ->
                send(notify, {:summary_stream, self()})
                :open
              end,
              fn
                :closed ->
                  {:halt, :closed}

                :open ->
                  receive do
                    {:chunk, text} -> {[{:text_delta, text}], :open}
                    :done -> {[@done], :closed}
                  end
              end,
              fn _ -> :ok end
            )

          {:ok, stream}

        _other ->
          {:ok, [{:text_delta, "the summary"}, @done]}
      end
    end

    def stream(_model, %Helyx.Context{messages: messages}, _opts) do
      lines = Enum.map_join(messages, "\n", &"#{&1.role}:#{Message.text(&1)}")
      {:ok, [{:text_delta, lines}, @done]}
    end
  end

  defp stop_watch(watcher) do
    ref = Process.monitor(watcher)
    send(watcher, :stop)
    assert_receive {:DOWN, ^ref, :process, ^watcher, _reason}, wait_ms()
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
    watcher = watch(session)

    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()
    provider_ref = Process.monitor(provider_pid)
    stop_watch(watcher)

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
    core =
      start_core([SilentProvider],
        sessions_dir: dir,
        turn_inactivity_ms: 600,
        idle_stop_ms: 80
      )

    {:ok, session} = start(core, model: "silent/drip", provider_opts: [notify: self()])
    {session_pid, session_ref} = monitor(session)
    watcher = watch(session)

    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()
    provider_ref = Process.monitor(provider_pid)
    stop_watch(watcher)

    chunks = ["a-", "b-", "c-", "d-", "e-", "f-", "g-", "h"]

    for chunk <- chunks do
      refute_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _}, 100
      send(provider_pid, {:delta, chunk})
    end

    send(provider_pid, :done)

    assert_receive {:DOWN, ^session_ref, :process, ^session_pid, {:shutdown, :idle}}, wait_ms()

    assert {:ok, resumed, _origin} = Helyx.Sessions.resume(core, id: session.id)
    {:ok, snapshot, _ref} = Session.subscribe(resumed)
    assert snapshot.turn == nil
    assert [_, %{role: :assistant} = answer] = snapshot.messages
    assert Message.text(answer) == Enum.join(chunks)
  end

  test "does not kill a turn while a live subscriber is watching, and arms once unsubscribed" do
    core = start_core([SilentProvider], turn_inactivity_ms: 100)
    {:ok, session} = start(core, model: "silent/hang", provider_opts: [notify: self()])
    watcher = watch(session)

    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()
    provider_ref = Process.monitor(provider_pid)

    refute_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _}, 220

    # Once unattended, the timer arms and ends the hung turn cleanly.
    stop_watch(watcher)

    assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid,
                    {:shutdown, :turn_inactivity_timeout}},
                   wait_ms()

    assert :ok = Session.abort(session)
    {:ok, snapshot, _ref} = Session.subscribe(session)
    assert snapshot.turn == nil
  end

  test "a subscriber with attends: false does not suppress the inactivity timer while attends: true does" do
    core = start_core([SilentProvider], turn_inactivity_ms: 100)
    {:ok, session} = start(core, model: "silent/hang", provider_opts: [notify: self()])
    non_attending = watch(session, attends: false)
    attending = watch(session, attends: true)

    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()
    provider_ref = Process.monitor(provider_pid)

    # While an attending subscriber is attached, the timer stays disarmed.
    refute_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _}, 220

    # Once the attending subscriber detaches, the remaining attends: false subscriber
    # does not suppress the inactivity deadline.
    stop_watch(attending)

    assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid,
                    {:shutdown, :turn_inactivity_timeout}},
                   wait_ms()

    stop_watch(non_attending)
    assert :ok = Session.abort(session)
    {:ok, snapshot, _ref} = Session.subscribe(session)
    assert snapshot.turn == nil
  end

  test "does not arm the inactivity timer while an ask is open", %{tmp_dir: dir} do
    core =
      start_core([Helyx.Test.Provider, Helyx.Test.Tool.Ask],
        sessions_dir: dir,
        turn_inactivity_ms: 100,
        idle_stop_ms: 50
      )

    {:ok, session} = start(core, model: "test/ask")
    {session_pid, session_ref} = monitor(session)
    watcher = watch(session, answers: true)

    :ok = Session.prompt(session, "go")
    assert %Event{data: %{ask_id: ask_id}} = List.last(collect_until(:ask))

    # Even if the subscriber disconnects while an ask is open, the turn waits.
    stop_watch(watcher)
    refute_receive {:DOWN, ^session_ref, :process, ^session_pid, _}, 220

    {:ok, snapshot, _ref} = Session.subscribe(session, answers: true)
    assert snapshot.turn != nil
    :ok = Session.answer(session, ask_id, %{"q" => "ok"})
    assert [%{outcome: :done}] = of_type(collect_until(:turn_end), :turn_end)
  end

  test "accepted steering resets the inactivity timer on an unattended turn", %{tmp_dir: dir} do
    core =
      start_core([SilentProvider],
        sessions_dir: dir,
        turn_inactivity_ms: 600,
        idle_stop_ms: 80
      )

    {:ok, session} = start(core, model: "silent/steer", provider_opts: [notify: self()])
    {session_pid, session_ref} = monitor(session)
    watcher = watch(session)

    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()
    provider_ref = Process.monitor(provider_pid)
    stop_watch(watcher)

    for i <- 1..8 do
      refute_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _}, 100
      assert :ok = Session.steer(session, "steer #{i}")
    end

    send(provider_pid, {:delta, "steered"})
    send(provider_pid, :done)

    assert_receive {:DOWN, ^session_ref, :process, ^session_pid, {:shutdown, :idle}}, wait_ms()

    assert {:ok, resumed, _origin} = Helyx.Sessions.resume(core, id: session.id)
    {:ok, snapshot, _ref} = Session.subscribe(resumed)
    assert [_, %{role: :assistant} = answer] = snapshot.messages
    assert Message.text(answer) == "steered"
  end

  test "terminates an unattended hung summary on turn inactivity", %{tmp_dir: dir} do
    core =
      start_core([SummaryProvider, SummaryPlugin],
        sessions_dir: dir,
        turn_inactivity_ms: 120,
        idle_stop_ms: 80
      )

    {:ok, session} = start(core, model: "sum/m")
    {session_pid, session_ref} = monitor(session)
    watcher = watch(session)

    :ok = Session.prompt(session, "summarize:hang")
    stop_watch(watcher)

    assert_receive {:DOWN, ^session_ref, :process, ^session_pid, {:shutdown, :idle}}, wait_ms()
    assert Helyx.Sessions.list_live(core) == []

    assert {:ok, resumed, _origin} = Helyx.Sessions.resume(core, id: session.id)
    {:ok, snapshot, _ref} = Session.subscribe(resumed)
    assert snapshot.turn == nil

    :ok = Session.prompt(resumed, "hello")
    assert [%{outcome: :done}] = of_type(collect_until(:turn_end), :turn_end)
  end

  test "summary streaming output past the inactivity interval resets the timer and completes",
       %{tmp_dir: dir} do
    core =
      start_core([DripSummaryProvider, SummaryPlugin],
        sessions_dir: dir,
        turn_inactivity_ms: 600,
        idle_stop_ms: 80
      )

    {:ok, session} = start(core, model: "drip/m", provider_opts: [notify: self()])
    {session_pid, session_ref} = monitor(session)
    watcher = watch(session)

    :ok = Session.prompt(session, "summarize:drip")
    assert_receive {:summary_stream, stream_pid}, wait_ms()
    stop_watch(watcher)

    chunks = ["one ", "two ", "three ", "four ", "five ", "six ", "seven ", "eight"]

    for chunk <- chunks do
      refute_receive {:DOWN, ^session_ref, :process, ^session_pid, _}, 100
      send(stream_pid, {:chunk, chunk})
    end

    send(stream_pid, :done)

    assert_receive {:DOWN, ^session_ref, :process, ^session_pid, {:shutdown, :idle}}, wait_ms()

    assert {:ok, resumed, _origin} = Helyx.Sessions.resume(core, id: session.id)
    {:ok, snapshot, _ref} = Session.subscribe(resumed)
    assert [_, %{role: :assistant} = answer] = snapshot.messages
    assert Message.text(answer) == "user:S:#{Enum.join(chunks)}\nuser:summarize:drip"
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
end
