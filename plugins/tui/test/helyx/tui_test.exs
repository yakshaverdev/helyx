defmodule Helyx.TUI.Test.Provider.Other do
  @moduledoc false
  # A second provider module, so a test can switch away from Fake and back.
  use Helyx.Provider.Loop

  @impl true
  def id, do: "other"

  @impl true
  def stream(_model, _context, _opts) do
    {:ok, [{:text_delta, "from other"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
  end
end

defmodule Helyx.TUITest do
  # The app callbacks, driven directly: mount subscribes the caller over
  # the wire, key events edit and send the composer, session events fold
  # into the view model. The fold itself is tested in view_model_test.exs.
  # The wire tests of the TUI are in tui/link_test.exs.
  use ExUnit.Case, async: true

  import Helyx.Test.TUIRender

  alias ExRatatui.Event.{Key, Mouse}
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Subscription
  alias ExRatatui.Widgets.{Block, Paragraph}
  alias Helyx.{Event, Message, Session}
  alias Helyx.Provider.Fake
  alias Helyx.TUI
  alias Helyx.TUI.{Selection, Transcript, ViewModel}

  setup do
    core = :"tui_core_#{System.unique_integer([:positive])}"

    plugins = [
      Fake,
      Helyx.TUI.Test.Provider.Other,
      Helyx.TUI.Test.Tool.Slow
    ]

    dir = Path.join(System.tmp_dir!(), "helyx-#{core}")
    on_exit(fn -> File.rm_rf(dir) end)

    start_supervised!({Helyx.Core, name: core, plugins: plugins, sessions_dir: dir})
    %{core: core}
  end

  defp mounted(core, model, responses) do
    :ok = Fake.script(core, model, responses)
    {:ok, session} = Helyx.Test.SavedSession.start(core, "fake/#{model}")
    mount!(session: session)
  end

  # The TUI uses only the wire (docs/features/tui-attach.md, decision 12):
  # the mount takes a new connection of the test process to a transport of
  # the Core of `:session`, so the events come to the test process as
  # `{:helyx_event, sub, event}`, decoded.
  # No terminal: the default size function forks and can block in a test (#730).
  # A clean folder is the cwd and the home of the mount, so the skills scan
  # finds nothing: the machine's own `~/.agents/skills` would otherwise add
  # a notice cell to every transcript, and the scroll tests count rows.
  defp mount!(opts) do
    opts = Keyword.update!(opts, :session, &Helyx.Test.TUIWire.link/1)
    clean = clean_dir()

    opts =
      opts |> Keyword.put_new(:cwd, clean) |> Keyword.put_new(:home, clean)

    {:ok, state} = TUI.mount(opts ++ [terminal_size_fn: fn -> {:error, :no_tty} end])
    branch_reply(state)
  end

  defp clean_dir do
    case Process.get(:tui_clean_dir) do
      nil ->
        dir =
          Path.join(System.tmp_dir!(), "helyx-tui-#{System.unique_integer([:positive])}")

        File.mkdir_p!(dir)
        ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
        Process.put(:tui_clean_dir, dir)
        dir

      dir ->
        dir
    end
  end

  # The session in Core that the TUI shows: a call of `Helyx.Session` on it
  # does not go through the connection of the TUI.
  defp core_session(state, core), do: %Session{id: state.session.id, core: core}

  # The snapshot of the session in Core from another process, so the test
  # process gets none of its events. Core makes it after each call that
  # came before, and a request of the TUI is such a call: it ends when
  # Core answered it.
  defp snapshot(state, core) do
    task = Task.async(fn -> Helyx.Test.Events.snapshot(core_session(state, core)) end)
    Task.await(task, Helyx.Test.Events.wait_ms())
  end

  # No event is new in Core since `seq`, by default the seq of the fold. An
  # event goes through the wire after Core makes it, so `refute_received`
  # alone cannot show that none was made.
  defp assert_no_event(state, core, seq \\ nil),
    do: assert(snapshot(state, core).seq == (seq || state.vm.seq))

  # The reply of the branch task, applied as the TUI process gets it. A
  # test waits for it after a mount or a turn_end: the task is linked to
  # the test process, and a git port that closes while OTP still starts
  # it prints an `erl_child_setup` line on stderr.
  defp branch_reply(%{branch_ref: ref} = state) do
    assert_receive {^ref, _branch} = reply
    {:noreply, state} = TUI.handle_info(reply, state)
    state
  end

  defp press(state, code, modifiers \\ []) do
    {:noreply, state} =
      TUI.handle_event(%Key{code: code, kind: "press", modifiers: modifiers}, state)

    state
  end

  # Row 2 of the footer.
  defp status_text(state) do
    {%Paragraph{text: [_location, line]}, _rect} =
      state |> TUI.render(%{width: 120, height: 10}) |> List.last()

    Enum.map_join(line.spans, & &1.content)
  end

  # Feeds arriving session events through handle_info until turn_end.
  defp drain(state) do
    receive do
      {:helyx_event, sub, %Event{} = event} ->
        {:noreply, state} = TUI.handle_info({:helyx_event, sub, event}, state)
        if event.type == :turn_end, do: branch_reply(state), else: drain(state)
    after
      Helyx.Test.Events.wait_ms() -> flunk("no turn_end; view model: #{inspect(state.vm)}")
    end
  end

  test "a rejected send keeps the composer text", %{core: core} do
    call = %Helyx.Message.ToolCall{
      id: "c",
      name: "slow",
      arguments: %{"ms" => 60_000, "text" => "x"}
    }

    state = mounted(core, "hold", [[call]])

    state = state |> press("g") |> press("o") |> press("enter")

    assert_receive {:helyx_event, _sub,
                    %Event{type: :message_end, data: %{message: %{role: :assistant}}}}

    for n <- 1..32, do: :ok = Session.steer(core_session(state, core), "s#{n}")

    state = state |> press("x") |> press("enter")
    assert ExRatatui.textarea_get_value(state.composer.input) == "x"
    assert state.vm.reason == "not sent: the queue is full"
    assert status_text(state) =~ "not sent: the queue is full"

    # The line does not wrap, so the reason comes before a long model ref.
    long = %{state | vm: %{state.vm | model: String.duplicate("m", 256)}}
    assert String.starts_with?(status_text(long), "✕ not sent: the queue is full ")

    # The release and the repeat of the rejected Enter keep the reason, and
    # do not edit the composer.
    for kind <- ["release", "repeat"] do
      {:noreply, kept} = TUI.handle_event(%Key{code: "enter", kind: kind}, state)
      assert kept.vm.reason == "not sent: the queue is full"
      assert ExRatatui.textarea_get_value(kept.composer.input) == "x"
    end

    # Enter again is a key press and a reject at once: the reason stays set.
    state = press(state, "enter")
    assert state.vm.reason == "not sent: the queue is full"

    # The follow-up queue has its own cap.
    for n <- 1..32, do: :ok = Session.follow_up(core_session(state, core), "f#{n}")
    state = state |> press("left") |> press("enter", ["alt"])
    assert state.vm.reason == "not sent: the queue is full"

    state = press(state, "y")
    assert state.vm.reason == nil
    assert ExRatatui.textarea_get_value(state.composer.input) == "yx"
    refute status_text(state) =~ "not sent"
  end

  test "a text over the session bound keeps the composer text", %{core: core} do
    state = mounted(core, "large", [])
    text = String.duplicate("a", Session.max_text_bytes() + 1)
    {:noreply, state} = TUI.handle_event(%ExRatatui.Event.Paste{content: text}, state)

    for modifiers <- [[], ["alt"]] do
      state = press(state, "enter", modifiers)
      assert state.vm.reason == "not sent: over 4 MiB"
      assert ExRatatui.textarea_get_value(state.composer.input) == text
    end

    refute_received {:helyx_event, _sub, _event}
    assert_no_event(state, core)
  end

  test "a paste and a modified key clear the reason", %{core: core} do
    state = mounted(core, "clear", [])

    for event <- [
          %ExRatatui.Event.Paste{content: "p"},
          %Key{code: "x", kind: "press", modifiers: ["ctrl"]}
        ] do
      rejected = %{state | vm: ViewModel.reject(state.vm, "r")}
      {:noreply, cleared} = TUI.handle_event(event, rejected)
      assert cleared.vm.reason == nil
    end
  end

  test "typing edits the composer and ignores command keys", %{core: core} do
    state = mounted(core, "typing", [])

    state = state |> press("h") |> press("i") |> press("!", ["shift"])
    assert ExRatatui.textarea_get_value(state.composer.input) == "hi!"

    state = press(state, "backspace")
    assert ExRatatui.textarea_get_value(state.composer.input) == "hi"

    state = state |> press("x", ["ctrl"]) |> press("f1")
    assert ExRatatui.textarea_get_value(state.composer.input) == "hi"

    # The widget owns the cursor: Home then typing inserts at the front.
    state = state |> press("home") |> press("a")
    assert ExRatatui.textarea_get_value(state.composer.input) == "ahi"

    {:noreply, state} = TUI.handle_event(%ExRatatui.Event.Paste{content: " there"}, state)
    assert ExRatatui.textarea_get_value(state.composer.input) == "a therehi"
  end

  test "enter sends the composer and the answer streams into the view model", %{core: core} do
    state = mounted(core, "answer", [["Hello ", "there."]])

    state = state |> press("h") |> press("i") |> press("enter")
    assert ExRatatui.textarea_get_value(state.composer.input) == ""

    state = drain(state)

    assert [%Helyx.Message{role: :user} = prompt, %Helyx.Message{role: :assistant} = answer] =
             ViewModel.cells(state.vm)

    assert Helyx.Message.text(prompt) == "hi"
    assert Helyx.Message.text(answer) == "Hello there."
    refute state.vm.running?
  end

  test "alt+enter sends a follow-up and enter with an empty composer does nothing", %{core: core} do
    state = mounted(core, "later", [["Done."]])

    state = press(state, "enter")
    refute_received {:helyx_event, _sub, _event}
    assert_no_event(state, core)

    state = state |> press("g") |> press("o") |> press("enter", ["alt"])
    state = drain(state)

    assert [%Helyx.Message{role: :user}, %Helyx.Message{role: :assistant}] =
             ViewModel.cells(state.vm)
  end

  test "escape aborts without blocking the caller", %{core: core} do
    state = mounted(core, "quiet", [])
    pid = Session.pid(core_session(state, core))
    :erlang.trace(pid, true, [:receive])
    {:noreply, _state} = TUI.handle_event(%Key{code: "esc", kind: "press"}, state)

    # The TUI's Task sends the abort over the wire, and a worker of the
    # server calls the session. A later call returns after the session
    # handled it, and the session sends its events before its reply.
    assert_receive {:trace, ^pid, :receive, {:"$gen_call", _from, :abort}}
    :sys.get_state(pid)
    refute_received {:helyx_event, _sub, %Event{type: :turn_end}}
    assert_no_event(state, core)
  end

  describe "ctrl+c" do
    defp ctrl_c(state),
      do: TUI.handle_event(%Key{code: "c", kind: "press", modifiers: ["ctrl"]}, state)

    test "the first clears the draft with no hint, a second quits", %{core: core} do
      state = core |> mounted("bye", []) |> press("h") |> press("i")

      assert {:noreply, state} = ctrl_c(state)
      assert value(state) == ""
      refute status_text(state) =~ "Ctrl+C again"
      assert {:stop, _state} = ctrl_c(state)
    end

    test "on an empty draft the first shows a hint, a second quits", %{core: core} do
      state = mounted(core, "bye", [])
      refute status_text(state) =~ "Ctrl+C again to quit"

      assert {:noreply, state} = ctrl_c(state)
      assert status_text(state) =~ "Ctrl+C again to quit"
      assert {:stop, _state} = ctrl_c(state)
    end

    test "a queue_dropped that fills the composer hides the hint", %{core: core} do
      {:noreply, state} = core |> mounted("bye", []) |> ctrl_c()
      assert status_text(state) =~ "Ctrl+C again to quit"

      event = %Event{
        type: :queue_dropped,
        session_id: state.session.id,
        instance_id: state.vm.instance_id,
        turn_id: nil,
        seq: state.vm.seq + 1,
        data: %{messages: [Helyx.Message.user("dropped")]}
      }

      {:noreply, state} = TUI.handle_info({:helyx_event, state.session_ref, event}, state)
      assert value(state) == "dropped"
      refute status_text(state) =~ "Ctrl+C again to quit"
    end

    test "the release of ctrl+c keeps the quit armed", %{core: core} do
      {:noreply, state} = core |> mounted("bye", []) |> ctrl_c()
      release = %Key{code: "c", kind: "release", modifiers: ["ctrl"]}

      assert {:noreply, state} = TUI.handle_event(release, state)
      assert {:stop, _state} = ctrl_c(state)
    end

    test "another key press or a paste between the two disarms the quit", %{core: core} do
      {:noreply, state} = core |> mounted("bye", []) |> ctrl_c()
      state = press(state, "a")
      assert value(state) == "a"
      refute status_text(state) =~ "Ctrl+C again"
      assert {:noreply, state} = ctrl_c(state)
      assert value(state) == ""

      {:noreply, state} = TUI.handle_event(%ExRatatui.Event.Paste{content: "p"}, state)
      assert value(state) == "p"
      assert {:noreply, _state} = ctrl_c(state)
    end

    # Order only: both arms start before either window ends, so the test
    # waits about one window. Each end reaches the TUI as handle_info would.
    test "the end of the window disarms the quit, and only its own arm", %{core: core} do
      {:noreply, state} = core |> mounted("bye", []) |> ctrl_c()
      {first, _hint?} = state.quit
      {:noreply, state} = state |> press("a") |> ctrl_c()
      {second, _hint?} = state.quit

      assert_receive {Helyx.TUI.Quit, ^first} = message, Helyx.Test.Events.wait_ms()
      assert {:noreply, state} = TUI.handle_info(message, state)
      assert {:stop, _state} = ctrl_c(state)

      assert_receive {Helyx.TUI.Quit, ^second} = message, Helyx.Test.Events.wait_ms()
      assert {:noreply, state} = TUI.handle_info(message, state)
      refute status_text(state) =~ "Ctrl+C again"
      assert {:noreply, _state} = ctrl_c(state)
    end
  end

  describe "busy indicator" do
    @spinner "[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]"

    defp busy_status(seconds), do: ~r/· #{@spinner} #{seconds}s$/u

    test "turn_start declares the one tick timer, turn_end removes it", %{core: core} do
      state = mounted(core, "busy", [])
      assert TUI.subscriptions(state) == []
      assert status_text(state) =~ "· idle"

      state = fold(state, :turn_start, %{})

      assert [%Subscription{id: :busy, kind: :interval, interval_ms: 100}] =
               TUI.subscriptions(state)

      assert status_text(state) =~ busy_status(0)

      # A second turn_start keeps the start time.
      assert fold(state, :turn_start, %{}).busy.started == state.busy.started

      state = state |> fold(:turn_end, %{outcome: :done}) |> branch_reply()
      assert TUI.subscriptions(state) == []
      assert status_text(state) =~ "· idle"
    end

    test "the seconds and the frame follow the time since the turn start", %{core: core} do
      state = core |> mounted("clock", []) |> fold(:turn_start, %{})
      # Move the start back 12.3 s instead of waiting.
      state = put_in(state.busy.started, state.busy.started - 12_300)
      {:noreply, state} = TUI.handle_info(:busy_tick, state)
      assert status_text(state) =~ busy_status(12)

      # The frame is the count of whole ticks since the start, modulo 10.
      for {ms, frame} <- [{0, "⠋"}, {900, "⠏"}, {1_000, "⠋"}, {12_300, "⠸"}] do
        assert status_text(put_in(state.busy.elapsed, ms)) =~ " #{frame} #{div(ms, 1000)}s"
      end
    end

    test "in the runtime, one timer ticks while a turn runs and none after", %{core: core} do
      call = %Message.ToolCall{id: "c", name: "slow", arguments: %{"ms" => 60_000, "text" => "x"}}
      :ok = Fake.script(core, "runtime", [[call], ["done"]])
      {:ok, session} = Session.start(core, model: "fake/runtime")
      # The TUI process takes the connection that the test process opened.
      link = Helyx.Test.TUIWire.link(session)
      tui = start_supervised!({TUI, session: link, test_mode: {120, 10}})
      assert ExRatatui.Runtime.snapshot(tui).subscription_count == 0

      :erlang.trace(tui, true, [:receive, :call])
      :erlang.trace_pattern({TUI, :handle_info, 2}, true, [])
      :ok = Session.steer(session, "go")
      assert_receive {:trace, ^tui, :receive, {:helyx_event, _sub, %Event{type: :turn_start}}}
      assert [%{id: :busy, active?: true}] = ExRatatui.Runtime.snapshot(tui).subscriptions

      # The runtime delivers the tick to handle_info/2 as :busy_tick.
      assert_receive {:trace, ^tui, :call,
                      {TUI, :handle_info, [:busy_tick, %{branch_ref: mount_ref}]}},
                     Helyx.Test.Events.wait_ms()

      assert [%{id: :busy, active?: true}] = ExRatatui.Runtime.snapshot(tui).subscriptions

      # The branch task of the mount, when its reply has not come yet: the
      # reply of the turn_end task below can come first.
      if mount_ref do
        assert_receive {:trace, ^tui, :call, {TUI, :handle_info, [{^mount_ref, _branch}, _]}}
      end

      :ok = Session.abort(session)
      assert_receive {:trace, ^tui, :receive, {:helyx_event, _sub, %Event{type: :turn_end}}}
      assert ExRatatui.Runtime.snapshot(tui).subscription_count == 0
      turn_branch_reply(tui, false)
    end

    # Takes the call traces of the TUI process in order, up to the reply of
    # the branch task that the turn_end started, so its git port never
    # outlives the stop of the TUI.
    defp turn_branch_reply(tui, ended?) do
      receive do
        {:trace, ^tui, :call, {TUI, :handle_info, [message, state]}} ->
          case message do
            {:helyx_event, _sub, %Event{type: :turn_end}} -> turn_branch_reply(tui, true)
            {ref, _branch} when ended? and ref == state.branch_ref -> :ok
            _ -> turn_branch_reply(tui, ended?)
          end
      after
        Helyx.Test.Events.wait_ms() -> flunk("no branch reply after the turn_end")
      end
    end

    test "a client that mounts during a turn takes the time of the turn from the snapshot",
         %{core: core} do
      snapshot = %Session.Snapshot{
        instance_id: "i",
        seq: 0,
        messages: [],
        turn: %{id: "t", partial: nil, elapsed_ms: 12_300},
        model: "fake/late",
        queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
        persisting: true,
        usage: %Helyx.Session.Totals{},
        context: nil
      }

      # A session process that answers the subscribe with this snapshot. The
      # wire subscribes with the default tail of 200 messages.
      test = self()

      spawn_link(fn ->
        {:ok, _} = Registry.register(Helyx.Core.sessions_registry(core), "late", nil)
        send(test, :registered)

        receive do
          {:"$gen_call", from, {:until, _, {:subscribe, _, _ref, {200, nil, true, true}}}} ->
            GenServer.reply(from, snapshot)
        end

        Process.sleep(:infinity)
      end)

      assert_receive :registered
      late = mount!(session: %Session{id: "late", core: core})
      assert [%Subscription{id: :busy}] = TUI.subscriptions(late)
      assert status_text(late) =~ busy_status(12)

      {:noreply, late} = TUI.handle_info(:busy_tick, late)
      assert late.busy.elapsed >= 12_300
    end
  end

  # The end signal is the `session_end` of the subscription on the wire
  # (`{:helyx_end, sub, reason}`); the link_test.exs covers `:stopped`.
  test "the TUI exits on the end signal of its session, and only then", %{core: core} do
    state = mounted(core, "gone", [])

    # A `:DOWN` of another monitor in the TUI process does nothing.
    # spawn_monitor/1: a monitor set after spawn/1 can give `:noproc`.
    spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, _ref, :process, _pid, :normal} = other
    assert {:noreply, ^state} = TUI.handle_info(other, state)

    # The end signal of another subscription does nothing.
    other = {:helyx_end, state.session_ref <> "x", :crashed}
    assert {:noreply, ^state} = TUI.handle_info(other, state)

    Process.exit(Session.pid(core_session(state, core)), :kill)
    sub = state.session_ref
    assert_receive {:helyx_end, ^sub, :crashed} = signal
    assert catch_exit(TUI.handle_info(signal, state)) == {:session_down, :crashed}
  end

  # The server side of the client `socket`: its process holds the
  # connection of the server.
  defp server_of(socket) do
    {:ok, {_ip, mine}} = :inet.sockname(socket)

    [server] =
      for port <- Port.list(),
          Port.info(port, :name) == {:name, ~c"tcp_inet"},
          :inet.peername(port) == {:ok, {{127, 0, 0, 1}, mine}},
          {:connected, pid} = Port.info(port, :connected),
          do: pid

    server
  end

  # docs/features/wire-protocol.md, "Close codes": a slow client, past its
  # credits or its outbound queue, gets a close with 4408 from the server,
  # which ends its connection; the TUI ends with it. The `:DOWN` of
  # another process does nothing. The link_test.exs closes a real slow
  # client.
  test "the TUI exits on the slow close of its connection, and only then", %{core: core} do
    state = mounted(core, "slow", [])
    conn = state.session.conn
    reason = {:shutdown, {:closed, 4408}}

    other = {:DOWN, make_ref(), :process, self(), reason}
    assert {:noreply, ^state} = TUI.handle_info(other, state)

    # The close that the server sends when its outbound queue is full.
    send(server_of(:sys.get_state(conn).socket), {:close, 4408})
    assert_receive {:DOWN, _ref, :process, ^conn, ^reason} = down
    assert catch_exit(TUI.handle_info(down, state)) == {:connection_down, reason}
    assert Helyx.TUI.Link.down_text(reason) == "the server closed a slow connection"
  end

  # Runs in the TUI process at the end of init, before the ack: waits until
  # the test suspends the caller of run/1, so the TUI can exit before the
  # caller monitors it.
  def hold_ack(_event, _measurements, _meta, {test, caller}) do
    if match?([^caller | _], Process.get(:"$ancestors", [])) do
      send(test, {:mounted, self()})
      receive do: (:suspended -> :ok)
    end
  end

  @tag :capture_log
  test "run/1 gives the reason of a crash that comes before its monitor", %{core: core} do
    {:ok, session} = Session.start(core, model: "fake/early")
    # The test process opens the connection, which the TUI takes.
    link = Helyx.Test.TUIWire.link(session)
    test = self()

    caller =
      spawn(fn ->
        receive do: (:go -> :ok)
        send(test, {:run, TUI.run(session: link, test_mode: {120, 10}, name: nil)})
      end)

    handler = {__MODULE__, caller}
    init_stop = [:ex_ratatui, :runtime, :init, :stop]
    :ok = :telemetry.attach(handler, init_stop, &__MODULE__.hold_ack/4, {test, caller})
    on_exit(fn -> :telemetry.detach(handler) end)

    send(caller, :go)
    assert_receive {:mounted, tui}
    true = :erlang.suspend_process(caller)
    send(tui, :suspended)
    ref = Process.monitor(tui)
    Process.exit(Session.pid(session), :kill)
    assert_receive {:DOWN, ^ref, :process, ^tui, {:session_down, :crashed}}
    true = :erlang.resume_process(caller)
    assert_receive {:run, {:error, {:session_down, :crashed}}}
  end

  test "a resumed session shows its history, then the notice only with resumed: true", %{
    core: core
  } do
    dir = Helyx.Core.config(core, :sessions_dir)
    call = %Message.ToolCall{id: "c1", name: "slow", arguments: %{"ms" => 0, "text" => "slept"}}
    :ok = Fake.script(core, "history", [[call], ["hello there"]])
    {:ok, session} = Session.start(core, model: "fake/history", sessions_dir: dir, cwd: dir)
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "hi")
    assert_receive {:helyx_event, %Event{type: :turn_end}}

    :ok =
      DynamicSupervisor.terminate_child(Helyx.Core.session_supervisor(core), Session.pid(session))

    assert Session.pid(session) == nil

    {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, cwd: dir)
    %{vm: vm} = mount!(session: resumed, resumed: true)

    # The live cell shapes: the user message, the assistant message and its
    # tool cell with the result, the reply, then the information cell.
    assert [
             %Message{role: :user},
             %Message{role: :assistant, content: [^call]},
             {:tool, ^call, line, %Message{role: :tool_result} = result},
             %Message{role: :assistant} = reply,
             {:infos, ["resumed session"]}
           ] = ViewModel.cells(vm)

    assert line == Helyx.TUI.CallLine.line(call)
    assert Message.text(result) == "slept"
    assert Message.text(reply) == "hello there"

    %{vm: live} = mount!(session: resumed)
    assert ViewModel.cells(live) == Enum.drop(ViewModel.cells(vm), -1)
  end

  # #606: the notice of a loss before the subscribe reached no client.
  test "a session that stopped saving before the mount shows the not-saved notice", %{
    core: core
  } do
    dir = Helyx.Core.config(core, :sessions_dir)
    {:ok, session} = Session.start(core, model: "fake/lost", sessions_dir: dir, cwd: dir)
    %{vm: held} = mount!(session: session)
    assert ViewModel.cells(held) == []

    Helyx.Test.UnsavedSession.stop_saving(session)

    %{vm: vm} = mount!(session: session)
    assert ViewModel.cells(vm) == [{:notice, Helyx.Reason.text(:not_saved)}]
  end

  test "mounting on a dead session exits instead of hanging", %{core: core} do
    :ok = Fake.script(core, "dead", [])
    {:ok, session} = Session.start(core, model: "fake/dead")

    pid = Session.pid(session)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    # The Registry drops the dead entry later, but a lookup by name skips a
    # dead pid.
    assert Session.pid(session) == nil
    link = Helyx.Test.TUIWire.link(session)
    {:monitors, monitors} = Process.info(self(), :monitors)

    assert catch_exit(TUI.mount(session: link)) == {:session_down, :session_not_found}

    # The mount took the connection, so its monitor is the one that the
    # mount leaves; it holds no other, such as one of the session.
    {:monitors, after_mount} = Process.info(self(), :monitors)
    assert after_mount -- monitors == [process: link.conn]
  end

  test "a send to an ended session loads it from its file", %{core: core} do
    state = mounted(core, "ended", [])
    :ok = GenServer.stop(Session.pid(core_session(state, core)))

    state = state |> press("x") |> press("enter")

    # The text resumes the session, because its file exists
    # (docs/features/idle-unload.md), so the composer takes it.
    assert ExRatatui.textarea_get_value(state.composer.input) == ""
    assert is_pid(Session.pid(core_session(state, core)))
  end

  test "a model switch to an ended session keeps the composer", %{core: core} do
    state = mounted(core, "ended", [])
    :ok = GenServer.stop(Session.pid(core_session(state, core)))

    ExRatatui.textarea_set_value(state.composer.input, "/model fake/other")
    state = press(state, "enter")
    assert List.last(ViewModel.cells(state.vm)) == {:notice, "the session ended"}
    assert ExRatatui.textarea_get_value(state.composer.input) == "/model fake/other"
  end

  test "every part has two columns of margin, and the composer a rounded box with a mark",
       %{core: core} do
    state = mounted(core, "frame", [])
    state = %{state | vm: ViewModel.info(state.vm, "resumed session"), location: "~/p (main)"}
    state = state |> press("h") |> press("i")
    terminal = ExRatatui.init_test_terminal(30, 8)
    :ok = ExRatatui.draw(terminal, TUI.render(state, %{width: 30, height: 8}))

    assert [
             "  · resumed session",
             "",
             "",
             "  ╭────────────────────────╮",
             "  │ › hi                   │",
             "  ╰────────────────────────╯",
             "  ~/p (main)",
             "  fake/frame · idle"
           ] ==
             terminal
             |> ExRatatui.get_buffer_content()
             |> String.split("\n")
             |> Enum.map(&String.trim_trailing/1)
  end

  @tag :tmp_dir
  test "the footer asks git for the branch of :cwd at mount and after each turn only",
       %{core: core, tmp_dir: dir} do
    {_, 0} = System.cmd("git", ["init", "-q", "-b", "one", dir])
    {:ok, session} = Session.start(core, model: "fake/branch")

    {:ok, state} =
      TUI.mount(
        session: Helyx.Test.TUIWire.link(session),
        cwd: dir,
        terminal_size_fn: fn -> {:error, :no_tty} end
      )

    refute state.location =~ "("
    state = branch_reply(state)
    assert state.location =~ ~r/ \(one\)$/

    {_, 0} = System.cmd("git", ["-C", dir, "symbolic-ref", "HEAD", "refs/heads/two"])
    state = fold(state, :turn_start, %{})
    assert state.branch_ref == nil
    # The reply of an older run is ignored, as is its `:DOWN`.
    %{branch_ref: old} = state = fold(state, :turn_end, %{outcome: :done})
    state = fold(state, :turn_end, %{outcome: :done})
    assert_receive {^old, _branch} = stale, 5_000
    assert {:noreply, ^state} = TUI.handle_info(stale, state)
    assert branch_reply(state).location =~ ~r/ \(two\)$/
  end

  test "the mark is drawn only inside a whole box, never on a border or in a margin" do
    composer = Helyx.TUI.Composer.new()

    mark? =
      &match?(
        [_box, _mark],
        Helyx.TUI.Composer.widgets(composer, %Rect{x: 2, width: &1, height: &2})
      )

    assert {mark?.(4, 3), mark?.(3, 3), mark?.(4, 2), mark?.(0, 0)} == {true, false, false, false}

    # A terminal of 3 columns has no room inside the margins: nothing shows.
    terminal = ExRatatui.init_test_terminal(3, 5)

    state = %{
      vm: view_model([]),
      scroll: nil,
      selection: nil,
      composer: composer,
      busy: nil,
      location: "~",
      quit: nil,
      list: nil,
      search: nil,
      question: nil,
      switch: nil
    }

    :ok = ExRatatui.draw(terminal, TUI.render(state, %{width: 3, height: 5}))
    refute ExRatatui.get_buffer_content(terminal) =~ "›"
  end

  test "tool results truncate after four lines, ignoring a trailing newline" do
    call = %Helyx.Message.ToolCall{id: "c", name: "bash", arguments: %{}}

    texts = fn output ->
      result = Helyx.Message.tool_result(call, {:ok, output})

      texts(view_model([{:tool, call, Helyx.TUI.CallLine.line(call), result}]))
    end

    for at_or_under <- ["1\n2\n3", "1\n2\n3\n4", "1\n2\n3\n4\n"] do
      refute Enum.any?(texts.(at_or_under), &String.contains?(&1, "more"))
    end

    assert "  … 1 more line (ctrl+o to expand)" in texts.("1\n2\n3\n4\n5")
    assert "  … 2 more lines (ctrl+o to expand)" in texts.("1\n2\n3\n4\n5\n6")
    refute "  5" in texts.("1\n2\n3\n4\n5")
  end

  test "an expanded view model shows every line of a tool result and no hint" do
    call = %Helyx.Message.ToolCall{id: "c", name: "bash", arguments: %{}}
    result = Helyx.Message.tool_result(call, {:ok, "1\n2\n3\n4\n5\n6\n"})
    vm = view_model([{:tool, call, Helyx.TUI.CallLine.line(call), result}])

    texts = texts(ViewModel.toggle_expanded(vm))
    assert Enum.filter(texts, &String.starts_with?(&1, "  ")) == Enum.map(1..6, &"  #{&1}")
    refute Enum.any?(texts, &String.contains?(&1, "more"))
  end

  test "the preview of a result that Core cut shows the cut notice" do
    call = %Helyx.Message.ToolCall{id: "c", name: "bash", arguments: %{}}
    output = Helyx.Message.cut_result(Enum.map_join(1..20_000, "\n", &"line #{&1}"))
    result = Helyx.Message.tool_result(call, {:ok, output})

    vm = view_model([{:tool, call, Helyx.TUI.CallLine.line(call), result}])
    texts = texts(vm)

    assert Enum.any?(texts, &String.contains?(&1, "[cut to"))
    assert Enum.any?(texts, &String.contains?(&1, "more lines"))

    # The full form shows the cut text, head and tail, and nothing more.
    full = texts(ViewModel.toggle_expanded(vm))
    assert "  [… cut …]" in full and "  line 1" in full and "  line 20000" in full
    refute "  line 10000" in full
    refute Enum.any?(full, &String.contains?(&1, "more lines"))
  end

  describe "wrapping by display width" do
    test "a narrow grapheme is one column, also with a combining mark" do
      assert wrapped(String.duplicate("a", 7), 5) == ["aaaaa", "aa"]

      assert wrapped(String.duplicate("e\u0301", 7), 5) == [
               String.duplicate("e\u0301", 5),
               String.duplicate("e\u0301", 2)
             ]
    end

    test "a CJK glyph is two columns, so no line goes past the width" do
      assert wrapped("日本語日本", 5) == ["日本", "語日", "本"]
      assert wrapped("a日本語", 5) == ["a日本", "語"]
      assert wrapped("한글ｆ", 4) == ["한글", "ｆ"]
    end

    test "an emoji, also one that a selector makes wide, is two columns" do
      for glyph <- ["\u2764\uFE0F", "✅", "👍"] do
        assert wrapped(String.duplicate(glyph, 3), 5) == [String.duplicate(glyph, 2), glyph]
      end
    end

    # ExRatatui draws each of these as two columns. The rule has no table of
    # the emoji sequences, so it counts each emoji in the grapheme.
    test "an emoji with a modifier, a joiner, or a flag is never split and never past the width" do
      thumb = "👍🏽"
      family = "👨\u200D👩\u200D👧"
      flag = "🇮🇳"

      for glyph <- [thumb, family, flag] do
        assert wrapped(String.duplicate(glyph, 3), 5) == [glyph, glyph, glyph]
      end

      assert wrapped(String.duplicate(thumb, 3), 8) == [thumb <> thumb, thumb]
    end

    test "a zero-width grapheme takes no column and stays on its line" do
      assert wrapped("abcde\u200B", 5) == ["abcde\u200B"]
    end

    test "a wide glyph at width one, and width zero, still give one glyph per line" do
      assert wrapped("日本", 1) == ["日", "本"]
      assert wrapped("ab", 0) == ["a", "b"]
    end

    test "an empty line is one empty row" do
      assert wrapped("", 5) == [""]
      assert wrapped("", 0) == [""]
    end

    # ExRatatui cuts a row at the edge of its area. A row that the width rule
    # counts too narrow loses a glyph here.
    test "the terminal library draws every wrapped row in full" do
      text = "a日本語ｆ한글👍🏽❤\uFE0F✅🇮🇳👨\u200D👩\u200D👧e\u0301⚡zक्षिस्त्रीநிกำｶﾞ🟠〈䷀z"

      # From 4: the widest glyph of the text is a Devanagari cluster of 4 columns.
      for width <- 4..11 do
        rows = Enum.reject(wrapped(text, width), &(&1 == ""))
        drawn = rows |> draw(width) |> String.replace(" ", "")
        assert drawn == Enum.join(rows, "\n"), "width #{width}"
      end
    end
  end

  test "control characters never reach the terminal" do
    call = %Helyx.Message.ToolCall{id: "c", name: "bash", arguments: %{}}
    result = Helyx.Message.tool_result(call, {:ok, "\e]0;evil\a\e[2Jcol1\tcol2\r"})

    texts =
      texts(
        view_model([
          Helyx.Message.user("hi\e[31m there"),
          {:tool, call, Helyx.TUI.CallLine.line(call), result}
        ])
      )

    assert "▌ hi[31m there" in texts
    assert "  ]0;evil[2Jcol1  col2" in texts
    refute Enum.any?(texts, &String.contains?(&1, "\e"))

    # Tool text is valid UTF-8 when it reaches the TUI (the session and
    # stream tests cover the repair), so a CSI is the character U+009B.
    csi = Helyx.Message.tool_result(call, {:ok, <<"a", 0x9B::utf8, "[2Jb">>})

    texts = texts(view_model([{:tool, call, Helyx.TUI.CallLine.line(call), csi}]))
    assert "  a[2Jb" in texts
  end

  test "the transcript renders width-bounded lines with tool cells" do
    call = %Helyx.Message.ToolCall{id: "c", name: "bash", arguments: %{"command" => "ls -la"}}
    result = Helyx.Message.tool_result(call, {:ok, "a\nb\nc\nd\ne\nf"})

    vm = %{
      view_model([
        Helyx.Message.user("hello world"),
        {:tool, call, Helyx.TUI.CallLine.line(call), result}
      ])
      | streaming: [%Helyx.Message.Text{text: String.duplicate("s", 35)}]
    }

    texts = texts(vm, 30)

    assert "▌ hello world" in texts
    assert Enum.any?(texts, &String.starts_with?(&1, "⚙ bash"))
    assert "  … 2 more lines (ctrl+o to" in texts
    assert String.duplicate("s", 30) in texts
    assert String.duplicate("s", 5) in texts
    assert Enum.all?(texts, &(String.length(&1) <= 30))
  end

  describe "scrollback" do
    # A 24 by 10 terminal: the transcript has 5 rows of 20 columns, inside
    # the margins. Each message is one row and one empty row. `resize/2`
    # gives the terminal a new size.
    defp size, do: Process.get(:terminal_size, {24, 10})

    defp resize(state, size) do
      Process.put(:terminal_size, size)
      {:noreply, state} = TUI.handle_event(%ExRatatui.Event.Resize{}, state)
      state
    end

    defp fold(state, type, data) do
      event = %Event{
        type: type,
        session_id: "s",
        instance_id: state.vm.instance_id,
        turn_id: "t",
        # The fold applies each seq once.
        seq: state.vm.seq + 1,
        data: data
      }

      # The seq goes back, so the events of the real session of the test
      # still apply.
      {:noreply, folded} = TUI.handle_info({:helyx_event, state.session_ref, event}, state)
      put_in(folded.vm.seq, state.vm.seq)
    end

    defp scroll_state(core, count) do
      :ok = Fake.script(core, "scroll", [["ok"]])
      {:ok, session} = Helyx.Test.SavedSession.start(core, "fake/scroll")

      state = mount!(session: session, terminal_size_fn: &size/0)
      Enum.reduce(1..count//1, state, &say(&2, "m#{&1}"))
    end

    defp say(state, text), do: fold(state, :message_end, %{message: Helyx.Message.user(text)})

    defp screen(state) do
      {width, height} = size()
      [{%Paragraph{text: lines}, _rect} | _] = TUI.render(state, %{width: width, height: height})
      line_texts(lines)
    end

    test "PgUp and PgDn move one screen, new output does not move the view", %{core: core} do
      state = scroll_state(core, 10)
      assert screen(state) == ["▌ m9", "▌ m10"]
      refute status_text(state) =~ "scrolled"

      state = press(state, "page_up")
      assert screen(state) == ["▌ m6", "▌ m7", "▌ m8"]
      assert status_text(state) =~ "scrolled"

      state = say(state, "new")
      assert screen(state) == ["▌ m6", "▌ m7", "▌ m8"]

      state = press(state, "page_down")
      assert screen(state) == ["▌ m9", "▌ m10"]
      assert status_text(state) =~ "scrolled"

      state = press(state, "page_down")
      assert screen(state) == ["▌ m10", "▌ new"]
      refute status_text(state) =~ "scrolled"
    end

    test "ctrl+o toggles the full text of tool results, held by the scroll rule", %{core: core} do
      call = %Message.ToolCall{id: "c", name: "bash", arguments: %{}}
      result = Message.tool_result(call, {:ok, Enum.map_join(1..8, "\n", &"o#{&1}")})
      cells = [{:tool, call, Helyx.TUI.CallLine.line(call), result}, Message.user("m1")]
      state = scroll_state(core, 0)
      refute state.vm.expanded?
      state = %{state | vm: %{state.vm | cells: :array.from_list(cells)}}
      ctrl_o = &press(&1, "o", ["ctrl"])

      assert screen(state) == ["  … 4 more lines", "(ctrl+o to expand)", "▌ m1"]
      expanded = ctrl_o.(state)
      assert {expanded.scroll, screen(expanded)} == {nil, ["  o7", "  o8", "▌ m1"]}
      assert ctrl_o.(expanded).vm == state.vm
      # No event changes the toggle.
      assert say(expanded, "m2").vm.expanded?

      # A scrolled view keeps its row while the rows from it fill a screen.
      top = expanded |> press("home") |> press("page_down")
      assert {top.scroll, screen(top)} == {{0, 5}, ["  o5", "  o6", "  o7", "  o8"]}
      # Short, the rows from {0, 5} no longer fill a screen: the view follows.
      short = ctrl_o.(top)
      assert {short.scroll, screen(short)} == {nil, screen(state)}

      for kind <- ["repeat", "release"] do
        key = %Key{code: "o", kind: kind, modifiers: ["ctrl"]}
        assert TUI.handle_event(key, state) == {:noreply, state}
      end

      # The copy reads the expanded rows. A toggle ends the selection: its
      # rows would hold other text.
      {{:noreply, selected}, ""} = mouse(top, "down", 2, 1)
      {{:noreply, selected}, ""} = mouse(selected, "drag", 5, 3)
      {{:noreply, _, render?: false}, copy} = mouse(selected, "up", 5, 3)
      assert copy == "\e]52;c;" <> Base.encode64("  o6\n  o7\n  o8") <> "\a"
      assert ctrl_o.(selected).selection == nil
    end

    test "a row that a collapse removes starts the view at its tool cell", %{core: core} do
      call = %Message.ToolCall{id: "c", name: "bash", arguments: %{}}
      result = Message.tool_result(call, {:ok, Enum.map_join(1..8, "\n", &"o#{&1}")})
      tool = {:tool, call, Helyx.TUI.CallLine.line(call), result}
      state = scroll_state(core, 0)
      cells = [tool | Enum.map(1..5, &Message.user("m#{&1}"))]
      state = %{state | vm: %{state.vm | cells: :array.from_list(cells)}}

      # Row 8 of the tool cell is "  o8"; the short form has 8 rows.
      deep = state |> press("o", ["ctrl"]) |> press("home") |> press("page_down")
      deep = wheel(deep, "scroll_down")
      assert {deep.scroll, hd(screen(deep))} == {{0, 8}, "  o8"}

      short = press(deep, "o", ["ctrl"])
      assert {short.scroll, tl(screen(short))} == {{0, 0}, ["  o1", "  o2", "  o3", "  o4"]}
      # A row that the item still has stays.
      assert press(press(short, "page_down"), "o", ["ctrl"]).scroll == {0, 5}
    end

    # The text of the drawn frame of a 24 by 10 terminal.
    defp frame_text(state) do
      terminal = ExRatatui.init_test_terminal(24, 10)
      :ok = ExRatatui.draw(terminal, TUI.render(state, %{width: 24, height: 10}))
      ExRatatui.get_buffer_content(terminal)
    end

    test "Ctrl+F finds text in place of the composer, and Escape keeps the view",
         %{core: core} do
      state = core |> scroll_state(10) |> press("x") |> press("f", ["ctrl"])
      assert frame_text(state) =~ "find:"

      state = state |> press("m") |> press("3")
      assert screen(state) == ["▌ m3", "▌ m4", "▌ m5"]
      assert status_text(state) =~ "scrolled"

      # The match is marked in the frame.
      assert Enum.any?(TUI.render(state, %{width: 24, height: 10}), fn {widget, rect} ->
               match?(%Block{style: %{bg: :yellow}}, widget) and rect.x == 4 and rect.y == 0
             end)

      # PgUp scrolls as usual; Enter moves the search and sends nothing.
      state = press(state, "page_up")
      assert screen(state) == ["▌ m1", "▌ m2", "▌ m3"]
      state = press(state, "enter")
      assert state.search.note == "no older match"

      # Escape closes the search and starts no abort Task, and the composer
      # comes back with its text. The trace of the spawns of this process is
      # complete after `trace_delivered`.
      :erlang.trace(self(), true, [:procs])
      state = press(state, "esc")
      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}
      :erlang.trace(self(), false, [:procs])
      refute_received {:trace, _, :spawn, _, _}

      assert state.search == nil
      assert screen(state) == ["▌ m1", "▌ m2", "▌ m3"]
      assert ExRatatui.textarea_get_value(state.composer.input) == "x"
      refute frame_text(state) =~ "find:"
    end

    test "the search line takes the rows of the composer, and other keys keep their rule",
         %{core: core} do
      # A composer of four lines leaves the transcript two rows.
      tall =
        Enum.reduce(
          ~w(a b c d),
          scroll_state(core, 10),
          &(&2 |> press(&1) |> press("j", ["ctrl"]))
        )

      tall = press(tall, "page_up")
      before = screen(tall)

      state = press(tall, "f", ["ctrl"])
      assert {state.scroll, screen(state)} == {tall.scroll, before}

      state = state |> press("m") |> press("9")
      assert screen(state) == ["▌ m9"]
      assert screen(press(state, "esc")) == ["▌ m9"]

      # The wheel scrolls and Ctrl+O toggles with the search open.
      assert wheel(state, "scroll_up").scroll != state.scroll
      expanded = press(state, "o", ["ctrl"])
      assert {expanded.vm.expanded?, expanded.search} == {true, state.search}

      # Ctrl+C keeps its rule: it clears the composer.
      cleared = press(state, "c", ["ctrl"])
      assert ExRatatui.textarea_get_value(cleared.composer.input) == ""
      assert cleared.search == state.search
      assert {:stop, _state} = ctrl_c(cleared)

      # A left press in the transcript starts a selection.
      assert {{:noreply, %{selection: %Selection{}}}, ""} = mouse(state, "down", 5, 0)
    end

    # The answer to a mouse event, with what it wrote to standard output.
    defp mouse(state, kind, x, y, button \\ "left") do
      ExUnit.CaptureIO.with_io(fn ->
        TUI.handle_event(%Mouse{kind: kind, button: button, x: x, y: y}, state)
      end)
    end

    defp wheel(state, kind) do
      {{:noreply, state}, ""} = mouse(state, kind, 5, 2, "")
      state
    end

    test "a wheel step moves three rows, and one that moves nothing draws no frame",
         %{core: core} do
      state = scroll_state(core, 10) |> wheel("scroll_up")
      assert screen(state) == ["▌ m7", "▌ m8", "▌ m9"]
      assert status_text(state) =~ "scrolled"

      state = wheel(state, "scroll_down")
      assert screen(state) == ["▌ m9", "▌ m10"]
      assert state.scroll == nil
      assert {{:noreply, ^state, render?: false}, ""} = mouse(state, "scroll_down", 5, 2, "")

      top = Enum.reduce(1..10, state, fn _, acc -> press(acc, "page_up") end)
      assert {{:noreply, ^top, render?: false}, ""} = mouse(top, "scroll_up", 5, 2, "")

      short = scroll_state(core, 2)
      assert {{:noreply, ^short, render?: false}, ""} = mouse(short, "scroll_up", 5, 2, "")
    end

    test "a drag in the transcript copies with OSC 52, and a new size clears it", %{core: core} do
      state = scroll_state(core, 10)
      {{:noreply, state}, ""} = mouse(state, "down", 4, 1)
      {{:noreply, state}, ""} = mouse(state, "drag", 6, 3)
      # The release changes no state, so it draws no frame.
      {{:noreply, ^state, render?: false}, sequence} = mouse(state, "up", 6, 3)
      assert sequence == "\e]52;c;" <> Base.encode64("m9\n\nm10") <> "\a"

      marks =
        for {%Block{style: %{modifiers: [:reversed]}}, rect} <-
              TUI.render(state, %{width: 24, height: 10}),
            do: rect

      assert length(marks) == 3
      assert {{:noreply, ^state, render?: false}, ""} = mouse(state, "moved", 3, 3, "")
      assert resize(state, {30, 10}).selection == nil
    end

    test "a mouse press of any button clears the reason and draws", %{core: core} do
      state = scroll_state(core, 10)
      {{:noreply, selected}, _copy} = mouse(state, "down", 4, 1)
      rejected = %{selected | vm: ViewModel.reject(selected.vm, "not copied: over 75 KB")}

      for {button, x, y} <- [{"left", 0, 0}, {"left", 5, 7}, {"right", 5, 2}],
          selection <- [rejected.selection, nil] do
        assert {{:noreply, %{vm: %{reason: nil}}}, ""} =
                 mouse(%{rejected | selection: selection}, "down", x, y, button)
      end
    end

    test "a mouse event neither arms nor disarms the quit", %{core: core} do
      armed = core |> scroll_state(2) |> press("c", ["ctrl"])
      assert armed.quit != nil

      for {kind, button} <- [{"down", "left"}, {"up", "left"}, {"scroll_up", ""}, {"moved", ""}] do
        {answer, _copy} = mouse(armed, kind, 4, 1, button)
        assert elem(answer, 1).quit == armed.quit
      end

      {{:noreply, state}, ""} = mouse(scroll_state(core, 2), "down", 4, 1)
      assert state.quit == nil
    end

    test "on a terminal with no transcript row a drag copies nothing", %{core: core} do
      # 4 rows: the composer and the footer take all of them.
      Process.put(:terminal_size, {24, 4})
      state = core |> scroll_state(10) |> press("page_up")
      assert state.scroll != nil

      for {kind, x, y} <- [{"down", 4, 0}, {"drag", 6, 0}, {"up", 6, 0}], reduce: state do
        state ->
          {answer, ""} = mouse(state, kind, x, y)
          elem(answer, 1)
      end
    end

    test "the offset stops at the first row, and the same count of PgDn returns", %{core: core} do
      state = scroll_state(core, 6)
      up = Enum.reduce(1..50, state, fn _, acc -> press(acc, "page_up") end)
      assert screen(up) == ["▌ m1", "▌ m2", "▌ m3"]

      down = up |> press("page_down") |> press("page_down")
      assert down.scroll == nil
      assert screen(down) == ["▌ m5", "▌ m6"]
    end

    test "a transcript that fits the screen does not scroll", %{core: core} do
      state = core |> scroll_state(2) |> press("page_up")
      assert state.scroll == nil
      assert press(state, "page_down").scroll == nil
    end

    test "a position holds only when the rows to the end are more than one screen", %{core: core} do
      # 5 rows are one screen: a message of two rows, one of one row, and an
      # empty row after each. 4 rows and 5 rows do not scroll, 6 rows do.
      five = core |> scroll_state(0) |> say(String.duplicate("a", 30)) |> say("b")
      assert press(five, "page_up").scroll == nil
      assert press(scroll_state(core, 2), "page_up").scroll == nil
      assert press(scroll_state(core, 3), "page_up").scroll == {0, 0}
    end

    test "after a resize the row of the position is a row of its cell", %{core: core} do
      state = core |> scroll_state(0) |> say(String.duplicate("word ", 200))
      state = Enum.reduce(1..30, state, &say(&2, "m#{&1}"))
      state = Enum.reduce(1..13, state, fn _, acc -> press(acc, "page_up") end)
      assert {0, row} = state.scroll
      assert row > 20

      # At width 200 the first cell has 6 rows and the empty row.
      wide = resize(state, {204, 9})
      assert {index, row} = wide.scroll
      assert index > 0 and row < 2
      assert length(screen(wide)) in 2..3
    end

    test "a frame before the Resize event wraps only the cells on the screen", %{core: core} do
      state = core |> scroll_state(0) |> say(String.duplicate("a", 8_000))
      state = Enum.reduce(1..100, state, &say(&2, "m#{&1}"))
      state = Enum.reduce(1..61, state, fn _, acc -> press(acc, "page_up") end)
      assert {0, row} = state.scroll
      assert row > 200

      # The width changes, a typing key comes, and a frame is drawn. No check
      # of the position ran: the old row is far past the 41 rows of the cell.
      Process.put(:terminal_size, {204, 9})
      state = press(state, "x")
      assert {0, ^row} = state.scroll

      # Only the calls of the render process count: an async module that
      # renders at the same time calls the same function. A process cannot
      # trace its own calls, so the frame is drawn in another one.
      size = size()

      render =
        spawn_link(fn ->
          Process.put(:terminal_size, size)

          receive do
            {:go, test} -> send(test, {:rows, screen(state)})
          end

          receive do
            :stop -> :ok
          end
        end)

      wrap = {Transcript.Item, :rows, 2}
      :erlang.trace_pattern(wrap, true, [:local])
      :erlang.trace(render, true, [:call])
      send(render, {:go, self()})
      assert_receive {:rows, rows}
      :erlang.trace_pattern(wrap, false, [:local])
      ref = :erlang.trace_delivered(render)
      assert_receive {:trace_delivered, ^render, ^ref}
      send(render, :stop)
      {:messages, messages} = Process.info(self(), :messages)

      wraps =
        Enum.count(messages, &match?({:trace, ^render, :call, {Transcript.Item, :rows, _}}, &1))

      # The last row of the first cell is its empty row, then the next cells.
      assert wraps in 1..5
      assert rows == ["▌ m1", "▌ m2"]
    end

    test "a change of the composer height checks the position", %{core: core} do
      # Three new lines leave the transcript 2 rows; PgUp is then 4 rows from
      # the end. One line less gives 3 rows, two lines less give 4 rows: the
      # rest fits the screen, so the view follows the newest output again.
      state = scroll_state(core, 10)
      state = Enum.reduce(1..3, state, fn _, acc -> press(acc, "j", ["ctrl"]) end)
      state = press(state, "page_up")
      assert {_index, _row} = state.scroll

      state = press(state, "backspace")
      assert {_index, _row} = state.scroll
      assert press(state, "backspace").scroll == nil
    end

    test "on a small terminal the composer shrinks, so the drawn screen is the scroll screen",
         %{core: core} do
      # 12 rows: a full composer would leave the transcript no row. It gets
      # 9 rows, the transcript 1, and PgUp moves by that 1 row.
      Process.put(:terminal_size, {24, 12})
      state = scroll_state(core, 10)
      state = Enum.reduce(1..8, state, fn _, acc -> press(acc, "j", ["ctrl"]) end)

      [{_, transcript}, {_, composer}, _mark, _status] =
        TUI.render(state, %{width: 24, height: 12})

      assert {transcript.height, composer.height} == {1, 9}

      state = press(state, "page_up")
      assert screen(state) == ["▌ m10"]

      # At 7 rows the composer has 2 lines, at 6 one; below that the transcript has none.
      for {height, rows} <- [{7, {1, 4}}, {6, {1, 3}}, {5, {0, 3}}] do
        [{_, transcript}, {_, composer}, _mark, _] =
          TUI.render(state, %{width: 24, height: height})

        assert {transcript.height, composer.height} == rows
      end
    end

    test "an event at a moment with no terminal size returns to the newest output", %{core: core} do
      state = core |> scroll_state(10) |> press("page_up")
      Process.put(:terminal_size, {:error, :no_tty})
      assert say(state, "new").scroll == nil
    end

    test "with an empty composer Home and End go to the oldest and the newest output",
         %{core: core} do
      top = core |> scroll_state(10) |> press("home")
      assert top.scroll == {0, 0}
      assert screen(top) == ["▌ m1", "▌ m2", "▌ m3"]
      assert press(top, "end").scroll == nil
      assert press(top, "end", ["ctrl"]).scroll == {0, 0}

      # With text in the composer, they move its cursor and not the view.
      typed = top |> press("a") |> press("b") |> press("home")
      assert {typed.scroll, ExRatatui.textarea_cursor(typed.composer.input)} == {{0, 0}, {0, 0}}
      typed = press(typed, "end")
      assert {typed.scroll, ExRatatui.textarea_cursor(typed.composer.input)} == {{0, 0}, {0, 2}}

      # A transcript that fits the screen has no position to go to.
      assert press(scroll_state(core, 2), "home").scroll == nil
    end

    test "a sent prompt returns to the newest output", %{core: core} do
      state = core |> scroll_state(10) |> press("page_up")
      sent = state |> press("h") |> press("enter")
      assert sent.scroll == nil
      assert drain(sent).scroll == nil
    end

    test "with no terminal size the scroll keys return to the newest output", %{core: core} do
      state = scroll_state(core, 10)
      scrolled = press(state, "page_up")
      Process.put(:terminal_size, {:error, :no_tty})
      assert press(state, "page_up").scroll == nil
      assert press(scrolled, "page_up").scroll == nil
      assert press(scrolled, "page_down").scroll == nil
    end

    test "a notice while the view is in the open message keeps the row in its cell", %{core: core} do
      text = Enum.map_join(1..40, "\n", &"line#{&1}")

      state =
        core
        |> scroll_state(1)
        |> fold(:message_start, %{message: %Helyx.Message{role: :assistant, content: []}})
        |> fold(:message_update, %{text_delta: text})
        |> press("page_up")
        |> press("page_up")

      assert {1, row} = state.scroll
      {:noreply, state} = TUI.handle_event(%ExRatatui.Event.Paste{content: "/model"}, state)
      # The usage notice has three rows at width 20 and takes index 1.
      assert press(state, "enter").scroll == {2, row - 3}
    end

    test "one screen is the height minus 5 rows, and 1 row at that height or less", %{core: core} do
      for {height, rows} <- [{7, 2}, {6, 1}, {5, 1}, {4, 1}, {0, 1}] do
        Process.put(:terminal_size, {24, 10})
        state = scroll_state(core, 10)
        Process.put(:terminal_size, {24, height})
        # Row 19 is the empty row after m10, and row 18 is m10.
        assert press(state, "page_up").scroll == {div(20 - 2 * rows, 2), rem(20 - 2 * rows, 2)}
      end
    end

    test "the view moves by rows in a cell of wide glyphs, and no row is past the width",
         %{core: core} do
      # 59 glyphs of two columns in the 18 columns after the bar: 7 rows,
      # then the empty row.
      state = core |> scroll_state(0) |> say(String.duplicate("語", 59)) |> say("end")
      up = press(state, "page_up")
      assert up.scroll == {0, 0}
      row = "▌ " <> String.duplicate("語", 9)
      assert screen(up) == List.duplicate(row, 5)

      down = press(up, "page_down")
      assert down.scroll == nil
      assert screen(down) == [row, "▌ " <> String.duplicate("語", 5), "▌ end"]
    end

    test "a failed turn while the view is in the open message keeps the view in that message",
         %{core: core} do
      text = Enum.map_join(1..40, "\n", &"line#{&1}")

      state =
        core
        |> scroll_state(1)
        |> fold(:message_start, %{message: %Helyx.Message{role: :assistant, content: []}})
        |> fold(:message_update, %{text_delta: text})
        |> press("page_up")
        |> press("page_up")

      assert {1, _row} = state.scroll
      assert screen(state) == Enum.map(27..31, &"line#{&1}")

      # The session closes the open message with message_end before turn_end.
      for {stop, data} <- [
            aborted: %{outcome: :aborted},
            error: %{outcome: :error, error: "boom"}
          ] do
        message = %Helyx.Message{
          role: :assistant,
          content: [%Helyx.Message.Text{text: text}],
          stop_reason: stop
        }

        ended =
          state
          |> fold(:message_end, %{message: message})
          |> fold(:turn_end, data)
          |> branch_reply()

        assert ended.scroll == state.scroll
        assert screen(ended) == screen(state)
        assert status_text(ended) =~ "scrolled"
      end
    end

    test "a wider terminal never leaves the screen empty", %{core: core} do
      state = core |> scroll_state(0) |> say(String.duplicate("word ", 60)) |> press("page_up")
      assert {0, _row} = state.scroll

      wide = resize(state, {204, 9})
      assert wide.scroll == nil
      assert screen(wide) != []
    end
  end

  describe "/model" do
    defp submit(state, text) do
      {:noreply, state} = TUI.handle_event(%ExRatatui.Event.Paste{content: text}, state)
      press(state, "enter")
    end

    defp fold_model_change(state) do
      assert_receive {:helyx_event, sub, %Event{type: :model_change} = event}
      {:noreply, state} = TUI.handle_info({:helyx_event, sub, event}, state)
      state
    end

    defp last_answer(state), do: Helyx.Message.text(List.last(ViewModel.cells(state.vm)))

    defp last_prompt(state) do
      state.vm
      |> ViewModel.cells()
      |> Enum.filter(&match?(%Helyx.Message{role: :user}, &1))
      |> List.last()
      |> Helyx.Message.text()
    end

    test "a valid ref switches provider for the next turn, and back", %{core: core} do
      state = mounted(core, "switch", [["from fake"]])
      assert status_text(state) =~ "fake/switch"

      state = state |> submit("/model other/any") |> fold_model_change()
      assert ExRatatui.textarea_get_value(state.composer.input) == ""
      assert status_text(state) =~ "other/any"
      assert List.last(ViewModel.cells(state.vm)) == {:infos, ["model: other/any"]}
      assert snapshot(state, core).model == "other/any"

      state = state |> submit("hi") |> drain()
      assert last_answer(state) == "from other"

      state = state |> submit("  /model \u00A0 fake/switch ") |> fold_model_change()
      assert status_text(state) =~ "fake/switch"
      state = state |> submit("hi") |> drain()
      assert last_answer(state) == "from fake"
    end

    test "a rejected ref shows a notice and changes nothing", %{core: core} do
      state = mounted(core, "stay", [])

      for {text, notice} <- [
            {"/model nope/any", "unknown provider: nope"},
            {"/model fake", "invalid model ref"},
            {"/model fake/" <> String.duplicate("m", 252), "invalid model ref"},
            {"/model", "usage: /model"},
            {"/model fake/a b", "invalid model ref"},
            {"/model\u00A0fake/a\u00A0b", "invalid model ref"},
            {"/model \u00A0 ", "usage: /model"}
          ] do
        ExRatatui.textarea_set_value(state.composer.input, "")
        state = submit(state, text)

        assert {:notice, shown} = List.last(ViewModel.cells(state.vm))
        assert shown =~ notice
        # At most the provider id: never the whole ref, whatever its size.
        assert byte_size(shown) < 80
        assert ExRatatui.textarea_get_value(state.composer.input) == text
        assert status_text(state) =~ "fake/stay"
        assert snapshot(state, core).model == "fake/stay"
      end

      refute_received {:helyx_event, _sub, _event}
      assert_no_event(state, core)
    end

    test "a line that starts with /model but has no separator is a message as typed", %{
      core: core
    } do
      state = mounted(core, "plain", [["ok"], ["ok"], ["ok"]])

      state =
        Enum.reduce(["/models are fun", "/model-x"], state, fn text, state ->
          ExRatatui.textarea_set_value(state.composer.input, "")
          state = state |> submit(text) |> drain()
          assert ExRatatui.textarea_get_value(state.composer.input) == ""
          assert last_prompt(state) == text
          state
        end)

      assert_no_event(state, core)

      # A slash elsewhere, or another first word, is a message too.
      ExRatatui.textarea_set_value(state.composer.input, "")
      state = state |> submit("see /model") |> drain()
      assert last_answer(state) == "ok"
    end

    test "during a turn, with Enter or Alt+Enter, the command is never queued", %{core: core} do
      call = %Helyx.Message.ToolCall{
        id: "c",
        name: "slow",
        arguments: %{"ms" => 60_000, "text" => "x"}
      }

      state = mounted(core, "busy", [[call]])
      state = submit(state, "go")

      assert_receive {:helyx_event, _sub,
                      %Event{type: :message_end, data: %{message: %{role: :assistant}}}}

      for {text, model} <- [{"/model other/any", "other/any"}, {"/model fake/busy", "fake/busy"}] do
        {:noreply, _} = TUI.handle_event(%ExRatatui.Event.Paste{content: text}, state)
        press(state, "enter", if(model == "other/any", do: ["alt"], else: []))
        assert_receive {:helyx_event, _sub, %Event{type: :model_change, data: %{model: ^model}}}
        assert ExRatatui.textarea_get_value(state.composer.input) == ""
      end

      # A rejected command stays in the composer, and nothing joins a queue.
      {:noreply, _} = TUI.handle_event(%ExRatatui.Event.Paste{content: "/model nope/x"}, state)
      state = press(state, "enter", ["alt"])
      assert {:notice, "unknown provider: nope"} = List.last(ViewModel.cells(state.vm))
      assert ExRatatui.textarea_get_value(state.composer.input) == "/model nope/x"
      refute_received {:helyx_event, _sub, %Event{type: :queue_update}}
      assert %{steers: 0, follow_ups: 0} = snapshot(state, core).queue

      :ok = Session.abort(core_session(state, core))
    end

    test "the rule is on bytes: a line that only looks like the command is a message", %{
      core: core
    } do
      # The stated limit of the rule (feature doc, bounds table): an invisible
      # character inside the word, any character but whitespace before it (a
      # BOM too), and a homoglyph each make a message.
      lines = [
        "/mo\u200Bdel other/any",
        "\u3164/model other/any",
        "\uFEFF/model other/any",
        "\u2060 /model other/any",
        "/mo\u0434el other/any"
      ]

      state = mounted(core, "looks", Enum.map(lines, fn _ -> ["ok"] end))

      for text <- lines do
        ExRatatui.textarea_set_value(state.composer.input, "")
        state = state |> submit(text) |> drain()
        assert last_answer(state) == "ok"
        assert snapshot(state, core).model == "fake/looks"
      end
    end

    test "whitespace before the command word and invisible characters after it do not hide it",
         %{core: core} do
      state = mounted(core, "bom", [])

      for text <- ["/model\u200Bother/any", "\u2003 /model\u180E other/any"] do
        :ok = Session.set_model(core_session(state, core), "fake/bom")
        assert_receive {:helyx_event, _sub, %Event{type: :model_change}}
        ExRatatui.textarea_set_value(state.composer.input, "")
        submit(state, text)

        assert_receive {:helyx_event, _sub,
                        %Event{type: :model_change, data: %{model: "other/any"}}}

        assert ExRatatui.textarea_get_value(state.composer.input) == ""
      end

      # Inside the ref, or after it, such a character is the ref's problem:
      # it is not trimmed, so the ref is rejected, and nothing is sent.
      seq = snapshot(state, core).seq

      for text <- ["/model fake/a\u200Bb", "/model fake/ab\u200B"] do
        ExRatatui.textarea_set_value(state.composer.input, "")
        state = submit(state, text)
        assert {:notice, "invalid model ref" <> _} = List.last(ViewModel.cells(state.vm))
        assert ExRatatui.textarea_get_value(state.composer.input) == text
      end

      refute_received {:helyx_event, _sub, _event}
      assert_no_event(state, core, seq)
    end
  end

  describe "/compact" do
    # The fake provider keeps no history of its own, so the session answers
    # with its notice (docs/features/harness-compaction.md).
    test "asks the session to compact, and the composer clears", %{core: core} do
      state = mounted(core, "compact", [])
      state = submit(state, "/compact keep the plan")
      assert ExRatatui.textarea_get_value(state.composer.input) == ""

      state = drain(state)

      assert {:notice, "this provider keeps no history" <> _} =
               List.last(ViewModel.cells(state.vm))

      refute Enum.any?(ViewModel.cells(state.vm), &match?(%Helyx.Message{}, &1))
    end

    test "instructions over the session bound show a notice and are never sent", %{core: core} do
      state = mounted(core, "compact_large", [])
      text = "/compact " <> String.duplicate("a", Session.max_text_bytes() + 1)
      state = submit(state, text)
      assert {:notice, "not sent: over 4 MiB"} = List.last(ViewModel.cells(state.vm))
      assert ExRatatui.textarea_get_value(state.composer.input) == text
      refute_received {:helyx_event, _sub, _event}
      assert_no_event(state, core)
    end

    test "with no separator is a message as typed", %{core: core} do
      state = mounted(core, "compactly", [["ok"]])
      state = submit(state, "/compactly")
      assert ExRatatui.textarea_get_value(state.composer.input) == ""

      state = drain(state)

      assert [prompt, _answer] = ViewModel.cells(state.vm)
      assert Helyx.Message.text(prompt) == "/compactly"
    end
  end

  describe "/help" do
    test "adds one information cell with the commands and the keys, and starts no turn", %{
      core: core
    } do
      state = mounted(core, "help", [])
      cells = ViewModel.cells(state.vm)
      state = submit(state, " /help ")
      assert ExRatatui.textarea_get_value(state.composer.input) == ""
      assert [{:infos, [help]}] = ViewModel.cells(state.vm) -- cells

      for text <- ["/model provider/model", "/compact [instructions]", "/new", "/resume", "/help"],
          do: assert(help =~ text)

      for key <- ["Alt+Enter", "Escape", "PgUp", "Ctrl+O", "Ctrl+F", "Ctrl+C"],
          do: assert(help =~ key)

      refute_received {:helyx_event, _sub, _event}
      assert_no_event(state, core)
    end

    test "with an argument shows its usage", %{core: core} do
      text = "/help me"
      state = submit(mounted(core, "help_usage", []), text)
      assert {:notice, "usage: /help"} = List.last(ViewModel.cells(state.vm))
      assert ExRatatui.textarea_get_value(state.composer.input) == text
      assert_no_event(state, core)
      refute_received {:helyx_event, _sub, _event}
    end

    test "a longer word is a message as typed", %{core: core} do
      state = mounted(core, "helpful", [["ok"]])
      state = state |> submit("/helpful") |> drain()

      assert ExRatatui.textarea_get_value(state.composer.input) == ""
      assert [prompt, _answer] = ViewModel.cells(state.vm)
      assert Helyx.Message.text(prompt) == "/helpful"
    end
  end

  describe "multiline composer" do
    defp paste(state, text) do
      {:noreply, state} = TUI.handle_event(%ExRatatui.Event.Paste{content: text}, state)
      state
    end

    defp value(state), do: ExRatatui.textarea_get_value(state.composer.input)

    defp composer_height(state) do
      [_transcript, {_widget, %Rect{height: height}}, _mark, _status] =
        TUI.render(state, %{width: 40, height: 30})

      height
    end

    defp lines(count), do: Enum.map_join(1..count, "\n", &"l#{&1}\tx")

    defp marker(id, lines), do: "[Pasted text ##{id}, #{lines} lines]\u0001"

    test "Ctrl+J and Shift+Enter add a new line, Enter sends it all", %{core: core} do
      state = mounted(core, "lines", [["ok"]])

      state =
        state
        |> press("a")
        |> press("j", ["ctrl"])
        |> press("b")
        |> press("enter", ["shift"])
        |> press("c")

      assert value(state) == "a\nb\nc"

      state = state |> press("enter") |> drain()
      assert value(state) == ""
      assert [prompt, _answer] = ViewModel.cells(state.vm)
      assert Helyx.Message.text(prompt) == "a\nb\nc"
    end

    test "the composer grows to 8 lines and the transcript screen shrinks with it", %{
      core: core
    } do
      state = mounted(core, "grow", [])
      assert composer_height(state) == 3

      state = Enum.reduce(1..6, state, fn _, state -> press(state, "j", ["ctrl"]) end)
      assert composer_height(state) == 9

      state = press(state, "j", ["ctrl"])
      assert composer_height(state) == 10

      state = press(state, "j", ["ctrl"])
      assert ExRatatui.textarea_line_count(state.composer.input) == 9
      assert composer_height(state) == 10
    end

    test "a paste of 5 lines or fewer is text, with its tabs and new lines", %{core: core} do
      state = mounted(core, "short", [])

      for count <- [4, 5] do
        ExRatatui.textarea_set_value(state.composer.input, "")
        state = paste(state, lines(count))
        assert value(state) == lines(count)
        assert state.composer.pastes == %{}
      end

      # Lines count by new lines, not by bytes or characters.
      ExRatatui.textarea_set_value(state.composer.input, "")
      wide = Enum.map_join(1..5, "\n", fn _ -> "日本語\t🙂é" end)
      state = paste(state, wide)
      assert value(state) == wide
      assert paste(state, wide <> "\nü").composer.pastes |> Map.keys() == [marker(1, 6)]

      # A final new line does not start a line; CR and CRLF are new lines.
      ExRatatui.textarea_set_value(state.composer.input, "")
      state = paste(state, "a\r\nb\rc\nd\ne\n")
      assert value(state) == "a\nb\nc\nd\ne\n"
      assert state.composer.pastes == %{}

      # Control characters other than tab and new line drop.
      ExRatatui.textarea_set_value(state.composer.input, "")
      state = paste(state, "a\e[31mb\u009Bc")
      assert value(state) == "a[31mbc"
    end

    test "a paste of more than 5 lines is one marker and is sent in full", %{core: core} do
      state = mounted(core, "long", [["ok"]])
      big = lines(6) <> "\n"

      state = state |> press("é") |> paste(big) |> press("!") |> paste("ü\n" <> lines(19))
      assert value(state) == "é" <> marker(1, 6) <> "!" <> marker(2, 20)

      state = state |> press("enter") |> drain()
      assert [prompt, _answer] = ViewModel.cells(state.vm)
      assert Helyx.Message.text(prompt) == "é" <> big <> "!ü\n" <> lines(19)
      assert state.composer.pastes == %{}

      # The ids start again with the next prompt.
      state = paste(state, lines(6))
      assert value(state) == marker(1, 6)

      # A two-digit id and a three-digit count are one marker too.
      state = Enum.reduce(2..10, state, fn _, acc -> paste(acc, lines(6)) end)
      state = state |> paste(lines(100)) |> press("backspace")
      assert String.ends_with?(value(state), marker(10, 6))
      state = press(state, "backspace")
      assert String.ends_with?(value(state), marker(9, 6))
    end

    test "a deleted marker drops its paste, and a new marker gets a new id", %{core: core} do
      state = mounted(core, "drop", [["ok"]])
      state = state |> paste(lines(6)) |> paste(lines(7)) |> press("left") |> press("backspace")
      assert value(state) == marker(2, 7)
      assert Map.keys(state.composer.pastes) == [marker(2, 7)]

      state = state |> press("end") |> paste(lines(8))
      assert value(state) == marker(2, 7) <> marker(3, 8)

      state = state |> press("enter") |> drain()
      assert [prompt, _answer] = ViewModel.cells(state.vm)
      assert Helyx.Message.text(prompt) == lines(7) <> lines(8)
    end

    test "a marker is one unit for every key", %{core: core} do
      state = mounted(core, "unit", [])

      # Backspace right after a marker removes it whole.
      state = state |> press("ß") |> paste(lines(7)) |> press("x")
      state = press(state, "backspace")
      assert value(state) == "ß" <> marker(1, 7)
      state = press(state, "backspace")
      assert value(state) == "ß"

      # Up and Down keep the column, so they can put the cursor inside a
      # marker: text then goes after it, and Backspace removes it whole.
      ExRatatui.textarea_set_value(state.composer.input, "")
      state = state |> press("a") |> press("b") |> press("c") |> press("j", ["ctrl"])
      state = paste(state, lines(6))
      up_down = fn state -> state |> press("up") |> press("down") end

      state = state |> up_down.() |> press("x")
      assert value(state) == "abc\n" <> marker(2, 6) <> "x"
      state = state |> up_down.() |> paste("p") |> up_down.() |> press("j", ["ctrl"])
      assert value(state) == "abc\n" <> marker(2, 6) <> "\npx"
      state = state |> press("right") |> press("up") |> press("backspace")
      assert value(state) == "abc\n\npx"

      # Delete at the start of a marker or inside it removes it whole.
      ExRatatui.textarea_set_value(state.composer.input, "")
      state = state |> press("a") |> paste(lines(6)) |> press("z") |> press("home")
      state = state |> press("right") |> press("delete")
      assert value(state) == "az"
      state = state |> press("j", ["ctrl"]) |> paste(lines(6)) |> up_down.() |> press("delete")
      assert value(state) == "a\nz"

      # Left and Right pass over a marker in one step.
      ExRatatui.textarea_set_value(state.composer.input, "")
      state = state |> press("q") |> paste(lines(6)) |> press("r")
      state = state |> press("left") |> press("left") |> press("p")
      assert value(state) == "qp" <> marker(5, 6) <> "r"
      state = state |> press("right") |> press("s")
      assert value(state) == "qp" <> marker(5, 6) <> "sr"

      # Zero-width text after a marker does not stop the cursor short of its
      # end.
      ExRatatui.textarea_set_value(state.composer.input, "")
      state = state |> press("x") |> paste(lines(6)) |> press("\u200b") |> press("home")
      state = state |> press("right") |> press("right") |> press("y")
      assert value(state) == "x" <> marker(6, 6) <> "y\u200b"
      state = state |> press("home") |> press("right") |> press("delete")
      assert value(state) == "xy\u200b"
    end

    test "only the markers that the composer made are replaced", %{core: core} do
      state = mounted(core, "forge", [["ok"], ["ok"]])
      look = "[Pasted text #1, 6 lines]"

      # Typed or pasted, the text of a live marker is sent as it is, and
      # Backspace after them removes only the typed character.
      state = paste(state, lines(6))
      state = Enum.reduce(String.graphemes(look), state, &press(&2, &1))
      state = state |> paste(" " <> look) |> press("x") |> press("backspace")
      state = state |> press("enter") |> drain()
      assert [prompt, _answer] = ViewModel.cells(state.vm)
      assert Helyx.Message.text(prompt) == lines(6) <> look <> " " <> look

      # Ctrl+A, which only moves the cursor (#682), a key code with the end
      # character of a marker (the kitty sequence `ESC [ 1 u` gives one with
      # no modifier), or a paste with it cannot forge a marker: the key code
      # goes nowhere, and the paste drops the character.
      state = paste(state, lines(6)) |> press("a", ["ctrl"]) |> press("e", ["ctrl"])
      state = state |> press("\u0001") |> paste(look <> "\u0001")
      assert value(state) == marker(1, 6) <> look
      state = state |> press("enter") |> drain()
      assert Helyx.Message.text(Enum.at(ViewModel.cells(state.vm), 2)) == lines(6) <> look
    end

    test "a pasted tab after /model is a separator", %{core: core} do
      state = mounted(core, "tab", [["ok"]])

      # The Tab key indents in the composer.
      state = press(state, "tab")
      assert value(state) != ""
      ExRatatui.textarea_set_value(state.composer.input, "")

      state = state |> paste("/model\tother/any") |> press("enter")

      assert_receive {:helyx_event, _sub,
                      %Event{type: :model_change, data: %{model: "other/any"}}}

      assert value(state) == ""

      # A new line is whitespace: before the ref it separates, after it the
      # trim drops it. Text on a later line makes the ref invalid.
      for {text, model} <- [{"/model\nfake/r", "fake/r"}, {"/model fake/q\n", "fake/q"}] do
        state = state |> paste(text) |> press("enter")
        assert_receive {:helyx_event, _sub, %Event{type: :model_change, data: %{model: ^model}}}
        assert value(state) == ""
      end

      state = state |> paste("/model fake/a\nhello") |> press("enter")
      assert {:notice, "invalid model ref" <> _} = List.last(ViewModel.cells(state.vm))
      assert value(state) == "/model fake/a\nhello"
    end

    # The draft that waits behind a recalled prompt comes back after the send (#540).
    test "the draft comes back after a recalled prompt is sent", %{core: core} do
      state = mounted(core, "back", [["ok"], ["ok"], ["ok"]]) |> submit("first") |> drain()
      assert value(state) == ""

      draft = "fix the flaky test" <> marker(1, 6)
      state = state |> paste("fix the flaky test") |> paste(lines(6))
      assert value(state) == draft

      state = state |> press("up") |> press("!") |> press("enter") |> drain()
      assert Message.text(Enum.at(ViewModel.cells(state.vm), 2)) == "!first"
      # The cursor is at the end of the draft.
      state = press(state, "x")
      assert value(state) == draft <> "x"

      # The draft keeps its paste, and a new paste gets a new id.
      state = state |> press("backspace") |> paste(lines(7))
      assert value(state) == draft <> marker(2, 7)
      state = state |> press("enter") |> drain()

      assert Message.text(Enum.at(ViewModel.cells(state.vm), 4)) ==
               "fix the flaky test" <> lines(6) <> lines(7)

      # With no draft, the composer is empty after the send, and the ids start again.
      state = state |> press("up") |> press("enter") |> drain()
      assert value(state) == ""
      state = paste(state, lines(6))
      assert value(state) == marker(1, 6)

      # Ctrl+C clears the draft behind a recalled prompt: Down brings nothing back.
      {:noreply, state} = state |> press("up") |> ctrl_c()
      assert value(state) == ""
      assert value(press(state, "down")) == ""
    end

    test "the draft comes back after a recalled prompt switches the model", %{core: core} do
      state = mounted(core, "switch", [["ok"]]) |> submit("first") |> drain()
      state = state |> paste("draft") |> press("up")

      # A rejected ref changes nothing.
      ExRatatui.textarea_set_value(state.composer.input, "/model nope/any")
      state = press(state, "enter")
      assert {:notice, "unknown provider: nope"} = List.last(ViewModel.cells(state.vm))
      assert value(state) == "/model nope/any"

      ExRatatui.textarea_set_value(state.composer.input, "/model other/any")
      state = press(state, "enter")

      assert_receive {:helyx_event, _sub,
                      %Event{type: :model_change, data: %{model: "other/any"}}}

      assert value(state) == "draft"
      assert state.composer.recall == nil
    end
  end
end
