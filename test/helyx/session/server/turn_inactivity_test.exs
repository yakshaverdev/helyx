defmodule Helyx.Session.Server.TurnInactivityTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events
  import Helyx.Test.Idle, only: [monitor: 1, set_idle: 2, start: 2, watch: 1, watch: 2]
  import Helyx.Test.SessionCase

  alias Helyx.{Event, Message, Session, Sessions}
  alias Helyx.Session.Server.IdleStop
  alias Helyx.Test.{SummaryPlugin, SummaryProvider}

  @moduletag :tmp_dir

  defmodule SilentProvider do
    @moduledoc false
    @behaviour Helyx.Provider

    @impl true
    def id, do: "silent"

    @impl true
    def init(_model, _tools, opts), do: {:ok, %{turn_id: nil, notify: opts[:notify]}}

    @impl true
    def request({:turn, id, _context}, from, state) do
      if state.notify, do: send(state.notify, {:provider_pid, self()})
      {:ok, [{:reply, from, :ok}], %{state | turn_id: id}}
    end

    def request(_request, from, state), do: {:ok, [{:reply, from, :ok}], state}

    @impl true
    def info({:delta, text}, %{turn_id: id} = state),
      do: {:ok, [{:event, id, {:text_delta, text}}], state}

    def info(:done, %{turn_id: id} = state),
      do: {:ok, [{:event, id, {:done, %{stop_reason: :end_turn, usage: %{}}}}], state}

    def info(_message, state), do: {:ok, [], state}
  end

  defmodule DripSummaryProvider do
    @moduledoc false
    use Helyx.Provider.Loop

    @done {:done, %{stop_reason: :end_turn, usage: nil}}

    @impl true
    def id, do: "drip"

    @impl true
    def stream(_model, %Helyx.Context{system: ["SUMMARIZE"]}, opts) do
      send(:"drip_#{opts[:core]}", {:summary_stream, self()})
      {:ok, Stream.unfold(:open, &next_chunk/1)}
    end

    def stream(_model, %Helyx.Context{messages: messages}, _opts) do
      lines = Enum.map_join(messages, "\n", &"#{&1.role}:#{Message.text(&1)}")
      {:ok, [{:text_delta, lines}, @done]}
    end

    defp next_chunk(:closed), do: nil

    defp next_chunk(:open) do
      receive do
        {:chunk, text} -> {{:text_delta, text}, :open}
        :done -> {@done, :closed}
      end
    end
  end

  # Arm `:idle_stop_ms` per session after `watch/2` subscribes so startup/resume
  # never races idle unload on loaded runners (`Helyx.Test.Idle`).
  defp inactivity_core(plugins, dir, turn_ms) do
    start_core(plugins, sessions_dir: dir, turn_inactivity_ms: turn_ms)
  end

  defp stop_watch(watcher) do
    ref = Process.monitor(watcher)
    send(watcher, :stop)
    assert_receive {:DOWN, ^ref, :process, ^watcher, _reason}, wait_ms()
  end

  defp start_silent(core, model, watcher_opts) do
    {:ok, session} = start(core, model: model, provider_opts: [notify: self()])
    session_mon = monitor(session)
    watchers = Enum.map(watcher_opts, &watch(session, &1))
    set_idle(session, 80)
    :ok = Session.prompt(session, "go")
    assert_receive {:provider_pid, provider_pid}, wait_ms()
    {session, session_mon, provider_pid, Process.monitor(provider_pid), watchers}
  end

  defp assert_inactivity_down(provider_pid, provider_ref) do
    assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid,
                    {:shutdown, :turn_inactivity_timeout}},
                   wait_ms()
  end

  defp assert_idle_unload({session_pid, session_ref}) do
    assert_receive {:DOWN, ^session_ref, :process, ^session_pid, {:shutdown, :idle}}, wait_ms()
  end

  defp resumed_snapshot(core, session_id) do
    assert {:ok, resumed, _origin} = Sessions.resume(core, id: session_id)
    {:ok, snapshot, ref} = Session.subscribe(resumed)
    Process.demonitor(ref, [:flush])
    stop_session(resumed, fn _ -> :ok = Sessions.stop(resumed) end)
    snapshot
  end

  defp pulse(:delta, _session, pid, i), do: send(pid, {:delta, "#{i}-"})
  defp pulse(:steer, session, _pid, i), do: :ok = Session.steer(session, "steer #{i}")

  defp finish(:delta, pid), do: send(pid, :done)

  defp finish(:steer, pid) do
    send(pid, {:delta, "steered"})
    send(pid, :done)
  end

  defp run_reset_case(core, mode, model, expected) do
    {session, session_mon, provider_pid, provider_ref, [watcher]} =
      start_silent(core, model, [[]])

    stop_watch(watcher)

    for i <- 1..8 do
      refute_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _}, 100
      pulse(mode, session, provider_pid, i)
    end

    finish(mode, provider_pid)
    assert_idle_unload(session_mon)
    Process.demonitor(provider_ref, [:flush])

    snapshot = resumed_snapshot(core, session.id)
    assert snapshot.turn == nil, "#{mode}: expected nil turn, got #{inspect(snapshot.turn)}"
    assert [_, %{role: :assistant} = answer] = snapshot.messages
    assert Message.text(answer) == expected, "#{mode}: got #{inspect(Message.text(answer))}"
  end

  test "attending subscribers suppress inactivity; detaching stops silent turn and unloads",
       %{tmp_dir: dir} do
    core = inactivity_core([SilentProvider], dir, 100)

    # Default (attends: true) subscriber suppresses inactivity; detaching terminates and unloads.
    {session, session_mon, provider_pid, provider_ref, [watcher]} =
      start_silent(core, "silent/hang", [[]])

    refute_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _}, 220
    stop_watch(watcher)
    assert_inactivity_down(provider_pid, provider_ref)
    assert_idle_unload(session_mon)
    assert Sessions.list_live(core) == []
    assert resumed_snapshot(core, session.id).turn == nil

    # Explicit attends: true suppresses inactivity; remaining attends: false does not.
    {session, {_pid, session_ref}, provider_pid, provider_ref, [non_attending, attending]} =
      start_silent(core, "silent/hang", [[attends: false], [attends: true]])

    Process.demonitor(session_ref, [:flush])
    refute_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _}, 220
    stop_watch(attending)
    assert_inactivity_down(provider_pid, provider_ref)

    assert :ok = Session.abort(session)
    {:ok, snapshot, ref} = Session.subscribe(session)
    assert snapshot.turn == nil
    Process.demonitor(ref, [:flush])
    stop_watch(non_attending)
  end

  test "streaming deltas and accepted steering each reset the inactivity timer",
       %{tmp_dir: dir} do
    core = inactivity_core([SilentProvider], dir, 600)

    cases = [
      {:delta, "silent/drip", "1-2-3-4-5-6-7-8-"},
      {:steer, "silent/steer", "steered"}
    ]

    for {mode, model, expected} <- cases, do: run_reset_case(core, mode, model, expected)
  end

  test "does not arm the inactivity timer while an ask is open", %{tmp_dir: dir} do
    core = inactivity_core([Helyx.Test.Provider, Helyx.Test.Tool.Ask], dir, 100)
    {:ok, session} = start(core, model: "test/ask")
    {session_pid, session_ref} = monitor(session)
    watcher = watch(session, answers: true)
    set_idle(session, 50)

    :ok = Session.prompt(session, "go")
    assert %Event{data: %{ask_id: ask_id}} = List.last(collect_until(:ask))

    # Even if the subscriber disconnects while an ask is open, the turn waits.
    stop_watch(watcher)
    refute_receive {:DOWN, ^session_ref, :process, ^session_pid, _}, 220

    {:ok, snapshot, ref} = Session.subscribe(session, answers: true)
    assert snapshot.turn != nil
    :ok = Session.answer(session, ask_id, %{"q" => "ok"})
    assert [%{outcome: :done}] = of_type(collect_until(:turn_end), :turn_end)
    Process.demonitor(ref, [:flush])
  end

  test "terminates an unattended hung summary on turn inactivity", %{tmp_dir: dir} do
    core = inactivity_core([SummaryProvider, SummaryPlugin], dir, 120)
    {:ok, session} = start(core, model: "sum/m")
    session_mon = monitor(session)
    watcher = watch(session)
    set_idle(session, 80)

    :ok = Session.prompt(session, "summarize:hang")
    stop_watch(watcher)
    assert_idle_unload(session_mon)
    assert Sessions.list_live(core) == []

    assert {:ok, resumed, _origin} = Sessions.resume(core, id: session.id)
    {:ok, snapshot, ref} = Session.subscribe(resumed)
    assert snapshot.turn == nil
    :ok = Session.prompt(resumed, "hello")
    assert [%{outcome: :done}] = of_type(collect_until(:turn_end), :turn_end)
    Process.demonitor(ref, [:flush])
  end

  test "summary streaming output past the inactivity interval resets the timer and completes",
       %{tmp_dir: dir} do
    core = inactivity_core([DripSummaryProvider, SummaryPlugin], dir, 600)
    Process.register(self(), :"drip_#{core}")
    {:ok, session} = start(core, model: "drip/m")
    {session_pid, session_ref} = session_mon = monitor(session)
    watcher = watch(session)
    set_idle(session, 80)

    :ok = Session.prompt(session, "summarize:drip")
    assert_receive {:summary_stream, stream_pid}, wait_ms()
    stop_watch(watcher)

    chunks = ~w(one two three four five six seven eight)

    for chunk <- chunks do
      refute_receive {:DOWN, ^session_ref, :process, ^session_pid, _}, 100
      send(stream_pid, {:chunk, chunk <> " "})
    end

    send(stream_pid, :done)
    assert_idle_unload(session_mon)

    assert [_, %{role: :assistant} = answer] = resumed_snapshot(core, session.id).messages
    expected = "user:S:#{Enum.map_join(chunks, &"#{&1} ")}\nuser:summarize:drip"
    assert Message.text(answer) == expected
  end

  test "validates the :turn_inactivity_ms Core option" do
    core = start_core([Helyx.Test.Provider], turn_inactivity_ms: nil)
    assert Helyx.Core.config(core, :turn_inactivity_ms) == nil

    for bad <- [0, -1, 1.5, "100", :never, IdleStop.max_ms() + 1] do
      result =
        Helyx.Core.start_link(
          name: :"core_#{System.unique_integer([:positive])}",
          plugins: [Helyx.Test.Provider],
          turn_inactivity_ms: bad
        )

      assert result == {:error, {:invalid_option, :turn_inactivity_ms}},
             "turn_inactivity_ms=#{inspect(bad)} got #{inspect(result)}"
    end
  end
end
