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

  alias ExRatatui.Event.{Key, Mouse, Paste}
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Subscription
  alias ExRatatui.Widgets.{Block, Paragraph}
  alias Helyx.{Event, Message, Session}
  alias Helyx.Provider.Fake
  alias Helyx.TUI
  alias Helyx.TUI.{Selection, Transcript, ViewModel}

  setup ctx do
    if ctx[:pure] do
      :ok
    else
      core = :"tui_core_#{System.unique_integer([:positive])}"
      plugins = [Fake, Helyx.TUI.Test.Provider.Other, Helyx.TUI.Test.Tool.Slow]
      dir = Path.join(System.tmp_dir!(), "helyx-#{core}")
      on_exit(fn -> File.rm_rf(dir) end)

      start_supervised!({Helyx.Core, name: core, plugins: plugins, sessions_dir: dir})
      %{core: core}
    end
  end

  defp mounted(core, model, responses) do
    :ok = Fake.script(core, model, responses)
    {:ok, session} = Helyx.Test.SavedSession.start(core, "fake/#{model}")
    mount!(session: session)
  end

  # The TUI uses only the wire (docs/features/tui-attach.md, decision 12):
  # mount opens a wire connection, disables TTY size probing (#730), and uses
  # an empty cwd/home so local skills never add notice cells.
  defp mount!(opts) do
    opts = Keyword.update!(opts, :session, &Helyx.Test.TUIWire.link/1)
    clean = clean_dir()
    opts = opts |> Keyword.put_new(:cwd, clean) |> Keyword.put_new(:home, clean)

    {:ok, state} = TUI.mount(opts ++ [terminal_size_fn: fn -> {:error, :no_tty} end])
    branch_reply(state)
  end

  defp clean_dir do
    case Process.get(:tui_clean_dir) do
      nil ->
        dir = Path.join(System.tmp_dir!(), "helyx-tui-#{System.unique_integer([:positive])}")
        File.mkdir_p!(dir)
        ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
        Process.put(:tui_clean_dir, dir)
        dir

      dir ->
        dir
    end
  end

  defp core_session(state, core), do: %Session{id: state.session.id, core: core}

  defp snapshot(state, core) do
    task = Task.async(fn -> Helyx.Test.Events.snapshot(core_session(state, core)) end)
    Task.await(task, Helyx.Test.Events.wait_ms())
  end

  # Events cross the wire asynchronously, so `refute_received` alone cannot prove Core emitted none.
  defp assert_no_event(state, core),
    do: assert(snapshot(state, core).seq == state.vm.seq)

  # Wait for the linked git branch task reply so its port never outlives the test.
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

  defp paste(state, text) do
    {:noreply, state} = TUI.handle_event(%Paste{content: text}, state)
    state
  end

  defp value(state), do: ExRatatui.textarea_get_value(state.composer.input)

  defp status_text(state) do
    {%Paragraph{text: [_location, line]}, _rect} =
      state |> TUI.render(%{width: 120, height: 10}) |> List.last()

    Enum.map_join(line.spans, & &1.content)
  end

  defp drain(state) do
    receive do
      {:helyx_event, sub, %Event{} = event} ->
        {:noreply, state} = TUI.handle_info({:helyx_event, sub, event}, state)
        if event.type == :turn_end, do: branch_reply(state), else: drain(state)
    after
      Helyx.Test.Events.wait_ms() -> flunk("no turn_end; view model: #{inspect(state.vm)}")
    end
  end

  defp fold(state, type, data) do
    event = %Event{
      type: type,
      session_id: "s",
      instance_id: state.vm.instance_id,
      turn_id: "t",
      seq: state.vm.seq + 1,
      data: data
    }

    # Restore seq so real session events still apply.
    {:noreply, folded} = TUI.handle_info({:helyx_event, state.session_ref, event}, state)
    put_in(folded.vm.seq, state.vm.seq)
  end

  defp ctrl_c(state),
    do: TUI.handle_event(%Key{code: "c", kind: "press", modifiers: ["ctrl"]}, state)

  defp submit(state, text), do: state |> paste(text) |> press("enter")

  test "a rejected send keeps the composer text across steer/follow-up caps and clears on edit",
       %{core: core} do
    call = %Message.ToolCall{
      id: "c",
      name: "slow",
      arguments: %{"ms" => 60_000, "text" => "x"}
    }

    state = core |> mounted("hold", [[call]]) |> press("g") |> press("o") |> press("enter")

    assert_receive {:helyx_event, _sub,
                    %Event{type: :message_end, data: %{message: %{role: :assistant}}}}

    for n <- 1..32, do: :ok = Session.steer(core_session(state, core), "s#{n}")

    state = state |> press("x") |> press("enter")
    assert value(state) == "x"
    assert state.vm.reason == "not sent: the queue is full"
    assert status_text(state) =~ "not sent: the queue is full"

    # The line does not wrap, so the reason comes before a long model ref.
    long = %{state | vm: %{state.vm | model: String.duplicate("m", 256)}}
    assert String.starts_with?(status_text(long), "✕ not sent: the queue is full ")

    for kind <- ["release", "repeat"] do
      {:noreply, kept} = TUI.handle_event(%Key{code: "enter", kind: kind}, state)
      assert kept.vm.reason == "not sent: the queue is full"
      assert value(kept) == "x"
    end

    state = press(state, "enter")
    assert state.vm.reason == "not sent: the queue is full"

    for n <- 1..32, do: :ok = Session.follow_up(core_session(state, core), "f#{n}")
    state = state |> press("left") |> press("enter", ["alt"])
    assert state.vm.reason == "not sent: the queue is full"

    state = press(state, "y")
    assert state.vm.reason == nil
    assert value(state) == "yx"
    refute status_text(state) =~ "not sent"
  end

  test "composer typing, bounds, reason clearing, Enter/Alt+Enter sending, and Escape abort",
       %{core: core} do
    # Oversized text keeps composer and sends nothing; paste/ctrl-key clear reason.
    large = mounted(core, "large", [])
    over = String.duplicate("a", Session.max_text_bytes() + 1)
    large = paste(large, over)

    for modifiers <- [[], ["alt"]] do
      large = press(large, "enter", modifiers)
      assert large.vm.reason == "not sent: over 4 MiB"
      assert value(large) == over
    end

    refute_received {:helyx_event, _sub, _event}
    assert_no_event(large, core)

    ExRatatui.textarea_set_value(large.composer.input, "")

    for event <- [%Paste{content: "p"}, %Key{code: "x", kind: "press", modifiers: ["ctrl"]}] do
      rejected = %{large | vm: ViewModel.reject(large.vm, "r")}
      {:noreply, cleared} = TUI.handle_event(event, rejected)
      assert cleared.vm.reason == nil
    end

    # Typing, backspace, ignored command keys, Home cursor insert, paste.
    typing = mounted(core, "typing", [])
    typing = typing |> press("h") |> press("i") |> press("!", ["shift"])
    assert value(typing) == "hi!"
    typing = typing |> press("backspace") |> press("x", ["ctrl"]) |> press("f1")
    assert value(typing) == "hi"
    typing = typing |> press("home") |> press("a") |> paste(" there")
    assert value(typing) == "a therehi"

    # Empty Enter is a no-op; Enter streams answer; Alt+Enter sends follow-up.
    chat = mounted(core, "chat", [["Hello ", "there."], ["Done."]])
    chat = press(chat, "enter")
    refute_received {:helyx_event, _sub, _event}
    assert_no_event(chat, core)

    chat = chat |> press("h") |> press("i") |> press("enter")
    assert value(chat) == ""
    chat = drain(chat)

    assert [%Message{role: :user} = prompt, %Message{role: :assistant} = answer] =
             ViewModel.cells(chat.vm)

    assert {Message.text(prompt), Message.text(answer), chat.vm.running?} ==
             {"hi", "Hello there.", false}

    chat = chat |> press("g") |> press("o") |> press("enter", ["alt"]) |> drain()

    assert [_, _, %Message{role: :user} = p2, %Message{role: :assistant} = a2] =
             ViewModel.cells(chat.vm)

    assert {Message.text(p2), Message.text(a2)} == {"go", "Done."}

    # Escape aborts without blocking the caller.
    quiet = mounted(core, "quiet", [])
    pid = Session.pid(core_session(quiet, core))
    :erlang.trace(pid, true, [:receive])
    {:noreply, _} = TUI.handle_event(%Key{code: "esc", kind: "press"}, quiet)
    assert_receive {:trace, ^pid, :receive, {:"$gen_call", _from, :abort}}
    :sys.get_state(pid)
    refute_received {:helyx_event, _sub, %Event{type: :turn_end}}
    assert_no_event(quiet, core)
  end

  describe "ctrl+c" do
    test "clears draft or arms quit hint, respects release/queue_dropped/disarming keys",
         %{core: core} do
      base = mounted(core, "bye", [])
      refute status_text(base) =~ "Ctrl+C again to quit"

      # With draft: first clears with no hint, second quits.
      {:noreply, cleared} = base |> press("h") |> press("i") |> ctrl_c()
      assert value(cleared) == ""
      refute status_text(cleared) =~ "Ctrl+C again"
      assert {:stop, _} = ctrl_c(cleared)

      # Empty draft: first shows hint; release keeps armed; second quits.
      {:noreply, armed} = ctrl_c(base)
      assert status_text(armed) =~ "Ctrl+C again to quit"
      release = %Key{code: "c", kind: "release", modifiers: ["ctrl"]}
      assert {:noreply, still_armed} = TUI.handle_event(release, armed)
      assert {:stop, _} = ctrl_c(still_armed)

      # Another key press or paste disarms quit (note: composer.input is a mutable NIF).
      typed = press(armed, "a")
      assert value(typed) == "a"
      refute status_text(typed) =~ "Ctrl+C again"
      assert {:noreply, cleared2} = ctrl_c(typed)
      assert value(cleared2) == ""

      pasted = paste(cleared2, "p")
      assert value(pasted) == "p"
      assert {:noreply, cleared3} = ctrl_c(pasted)
      assert value(cleared3) == ""

      # queue_dropped filling composer hides hint.
      {:noreply, rearmed} = ctrl_c(%{cleared3 | quit: nil})
      assert status_text(rearmed) =~ "Ctrl+C again to quit"

      event = %Event{
        type: :queue_dropped,
        session_id: rearmed.session.id,
        instance_id: rearmed.vm.instance_id,
        turn_id: nil,
        seq: rearmed.vm.seq + 1,
        data: %{messages: [Message.user("dropped")]}
      }

      {:noreply, filled} = TUI.handle_info({:helyx_event, rearmed.session_ref, event}, rearmed)
      assert value(filled) == "dropped"
      refute status_text(filled) =~ "Ctrl+C again to quit"
    end

    # Both arms start before either window ends, so the test waits about one window.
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

    test "turn_start/turn_end manage tick timer and frame/seconds track elapsed time",
         %{core: core} do
      state = mounted(core, "busy", [])
      assert TUI.subscriptions(state) == []
      assert status_text(state) =~ "· idle"

      state = fold(state, :turn_start, %{})

      assert [%Subscription{id: :busy, kind: :interval, interval_ms: 100}] =
               TUI.subscriptions(state)

      assert status_text(state) =~ busy_status(0)
      assert fold(state, :turn_start, %{}).busy.started == state.busy.started

      # Move start back 12.3s instead of waiting.
      clocked = put_in(state.busy.started, state.busy.started - 12_300)
      {:noreply, clocked} = TUI.handle_info(:busy_tick, clocked)
      assert status_text(clocked) =~ busy_status(12)

      for {ms, frame} <- [{0, "⠋"}, {900, "⠏"}, {1_000, "⠋"}, {12_300, "⠸"}] do
        assert status_text(put_in(clocked.busy.elapsed, ms)) =~ " #{frame} #{div(ms, 1000)}s"
      end

      ended = state |> fold(:turn_end, %{outcome: :done}) |> branch_reply()
      assert TUI.subscriptions(ended) == []
      assert status_text(ended) =~ "· idle"
    end

    test "in the runtime, one timer ticks while a turn runs and none after", %{core: core} do
      call = %Message.ToolCall{id: "c", name: "slow", arguments: %{"ms" => 60_000, "text" => "x"}}
      :ok = Fake.script(core, "runtime", [[call], ["done"]])
      {:ok, session} = Session.start(core, model: "fake/runtime")
      link = Helyx.Test.TUIWire.link(session)
      tui = start_supervised!({TUI, session: link, test_mode: {120, 10}})
      assert ExRatatui.Runtime.snapshot(tui).subscription_count == 0

      :erlang.trace(tui, true, [:receive, :call])
      :erlang.trace_pattern({TUI, :handle_info, 2}, true, [])
      :ok = Session.steer(session, "go")
      assert_receive {:trace, ^tui, :receive, {:helyx_event, _sub, %Event{type: :turn_start}}}
      assert [%{id: :busy, active?: true}] = ExRatatui.Runtime.snapshot(tui).subscriptions

      assert_receive {:trace, ^tui, :call,
                      {TUI, :handle_info, [:busy_tick, %{branch_ref: mount_ref}]}},
                     Helyx.Test.Events.wait_ms()

      assert [%{id: :busy, active?: true}] = ExRatatui.Runtime.snapshot(tui).subscriptions

      # The turn-end branch reply below can arrive before the mount branch reply.
      if mount_ref do
        assert_receive {:trace, ^tui, :call, {TUI, :handle_info, [{^mount_ref, _branch}, _]}}
      end

      :ok = Session.abort(session)
      assert_receive {:trace, ^tui, :receive, {:helyx_event, _sub, %Event{type: :turn_end}}}
      assert ExRatatui.Runtime.snapshot(tui).subscription_count == 0
      turn_branch_reply(tui, false)
    end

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

  # Runs in the TUI process at the end of init, before the ack: holds until
  # the caller is suspended so the TUI can exit before run/1 monitors it.
  def hold_ack(_event, _measurements, _meta, {test, caller}) do
    if match?([^caller | _], Process.get(:"$ancestors", [])) do
      send(test, {:mounted, self()})
      receive do: (:suspended -> :ok)
    end
  end

  describe "session lifecycle, exits, and git branch" do
    test "exits only on own session_end or slow-close connection DOWN, and rejects dead mount",
         %{core: core} do
      # Session end signal: ignores unrelated DOWN and other subscription end.
      s1 = mounted(core, "gone", [])
      spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, _ref, :process, _pid, :normal} = other_down
      assert {:noreply, ^s1} = TUI.handle_info(other_down, s1)
      assert {:noreply, ^s1} = TUI.handle_info({:helyx_end, s1.session_ref <> "x", :crashed}, s1)

      Process.exit(Session.pid(core_session(s1, core)), :kill)
      sub = s1.session_ref
      assert_receive {:helyx_end, ^sub, :crashed} = signal
      assert catch_exit(TUI.handle_info(signal, s1)) == {:session_down, :crashed}

      # Slow close (4408) connection DOWN.
      s2 = mounted(core, "slow", [])
      conn = s2.session.conn
      reason = {:shutdown, {:closed, 4408}}
      assert {:noreply, ^s2} = TUI.handle_info({:DOWN, make_ref(), :process, self(), reason}, s2)

      send(server_of(:sys.get_state(conn).socket), {:close, 4408})
      assert_receive {:DOWN, _ref, :process, ^conn, ^reason} = down
      assert catch_exit(TUI.handle_info(down, s2)) == {:connection_down, reason}
      assert Helyx.TUI.Link.down_text(reason) == "the server closed a slow connection"

      # Mounting on a dead session exits instead of hanging and leaves only conn monitor.
      :ok = Fake.script(core, "dead", [])
      {:ok, dead} = Session.start(core, model: "fake/dead")
      pid = Session.pid(dead)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert Session.pid(dead) == nil

      link = Helyx.Test.TUIWire.link(dead)
      {:monitors, monitors} = Process.info(self(), :monitors)
      assert catch_exit(TUI.mount(session: link)) == {:session_down, :session_not_found}
      {:monitors, after_mount} = Process.info(self(), :monitors)
      assert after_mount -- monitors == [process: link.conn]
    end

    @tag :capture_log
    test "run/1 gives the reason of a crash that comes before its monitor", %{core: core} do
      {:ok, session} = Session.start(core, model: "fake/early")
      link = Helyx.Test.TUIWire.link(session)
      test = self()

      caller =
        spawn(fn ->
          receive do: (:go -> :ok)
          send(test, {:run, TUI.run(session: link, test_mode: {120, 10}, name: nil)})
        end)

      handler = {__MODULE__, caller}

      :ok =
        :telemetry.attach(
          handler,
          [:ex_ratatui, :runtime, :init, :stop],
          &__MODULE__.hold_ack/4,
          {test, caller}
        )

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

    test "resumed history/notice, not-saved notice, and ended-session send vs model switch",
         %{core: core} do
      dir = Helyx.Core.config(core, :sessions_dir)
      call = %Message.ToolCall{id: "c1", name: "slow", arguments: %{"ms" => 0, "text" => "slept"}}
      :ok = Fake.script(core, "history", [[call], ["hello there"]])
      {:ok, session} = Session.start(core, model: "fake/history", sessions_dir: dir, cwd: dir)
      {:ok, _, _} = Session.subscribe(session)
      :ok = Session.prompt(session, "hi")
      assert_receive {:helyx_event, %Event{type: :turn_end}}

      :ok =
        DynamicSupervisor.terminate_child(
          Helyx.Core.session_supervisor(core),
          Session.pid(session)
        )

      assert Session.pid(session) == nil

      {:ok, resumed, _} = Session.resume(core, sessions_dir: dir, cwd: dir)
      %{vm: vm} = mount!(session: resumed, resumed: true)

      assert [
               %Message{role: :user},
               %Message{role: :assistant, content: [^call]},
               {:tool, ^call, line, %Message{role: :tool_result} = result},
               %Message{role: :assistant} = reply,
               {:infos, ["resumed session"]}
             ] = ViewModel.cells(vm)

      assert line == Helyx.TUI.CallLine.line(call)
      assert {Message.text(result), Message.text(reply)} == {"slept", "hello there"}

      %{vm: live} = mount!(session: resumed)
      assert ViewModel.cells(live) == Enum.drop(ViewModel.cells(vm), -1)

      # #606: session that stopped saving before mount shows not-saved notice.
      {:ok, lost} = Session.start(core, model: "fake/lost", sessions_dir: dir, cwd: dir)
      assert ViewModel.cells(mount!(session: lost).vm) == []
      Helyx.Test.UnsavedSession.stop_saving(lost)

      assert ViewModel.cells(mount!(session: lost).vm) == [
               {:notice, Helyx.Reason.text(:not_saved)}
             ]

      # Send to ended session reloads it from file; model switch to ended session keeps composer.
      s_send = mounted(core, "ended", [])
      :ok = GenServer.stop(Session.pid(core_session(s_send, core)))
      s_send = s_send |> press("x") |> press("enter")
      assert value(s_send) == ""
      assert is_pid(Session.pid(core_session(s_send, core)))

      s_switch = mounted(core, "ended", [])
      :ok = GenServer.stop(Session.pid(core_session(s_switch, core)))
      ExRatatui.textarea_set_value(s_switch.composer.input, "/model fake/other")
      s_switch = press(s_switch, "enter")
      assert List.last(ViewModel.cells(s_switch.vm)) == {:notice, "the session ended"}
      assert value(s_switch) == "/model fake/other"
    end

    @tag :tmp_dir
    test "frame margins/box and git branch polling at mount and turn_end only",
         %{core: core, tmp_dir: dir} do
      # Every part has 2 columns of margin, rounded composer box with mark.
      frame = mounted(core, "frame", [])
      frame = %{frame | vm: ViewModel.info(frame.vm, "resumed session"), location: "~/p (main)"}
      frame = frame |> press("h") |> press("i")
      terminal = ExRatatui.init_test_terminal(30, 8)
      :ok = ExRatatui.draw(terminal, TUI.render(frame, %{width: 30, height: 8}))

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

      # Footer polls git branch at mount and after turn_end only; ignores stale reply.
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
      %{branch_ref: old} = state = fold(state, :turn_end, %{outcome: :done})
      state = fold(state, :turn_end, %{outcome: :done})
      assert_receive {^old, _branch} = stale, 5_000
      assert {:noreply, ^state} = TUI.handle_info(stale, state)
      assert branch_reply(state).location =~ ~r/ \(two\)$/
    end
  end

  describe "rendering, truncation, sanitization, and wrapping" do
    @describetag :pure

    test "composer mark guards, tool result truncation/expand/cut preview, control-char stripping, and transcript bounds" do
      # Mark drawn only inside a whole box, never on border/margin.
      composer = Helyx.TUI.Composer.new()

      mark? =
        &match?(
          [_box, _mark],
          Helyx.TUI.Composer.widgets(composer, %Rect{x: 2, width: &1, height: &2})
        )

      assert {mark?.(4, 3), mark?.(3, 3), mark?.(4, 2), mark?.(0, 0)} ==
               {true, false, false, false}

      terminal = ExRatatui.init_test_terminal(3, 5)

      tiny_state = %{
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

      :ok = ExRatatui.draw(terminal, TUI.render(tiny_state, %{width: 3, height: 5}))
      refute ExRatatui.get_buffer_content(terminal) =~ "›"

      # Tool result truncation (>4 lines, ignoring trailing newline), expansion, and Core cut preview.
      call = %Message.ToolCall{id: "c", name: "bash", arguments: %{}}
      line = Helyx.TUI.CallLine.line(call)

      tool_texts = fn out ->
        texts(view_model([{:tool, call, line, Message.tool_result(call, {:ok, out})}]))
      end

      for ok_out <- ["1\n2\n3", "1\n2\n3\n4", "1\n2\n3\n4\n"] do
        refute Enum.any?(tool_texts.(ok_out), &String.contains?(&1, "more"))
      end

      assert "  … 1 more line (ctrl+o to expand)" in tool_texts.("1\n2\n3\n4\n5")
      assert "  … 2 more lines (ctrl+o to expand)" in tool_texts.("1\n2\n3\n4\n5\n6")
      refute "  5" in tool_texts.("1\n2\n3\n4\n5")

      six_vm =
        view_model([{:tool, call, line, Message.tool_result(call, {:ok, "1\n2\n3\n4\n5\n6\n"})}])

      expanded = texts(ViewModel.toggle_expanded(six_vm))
      assert Enum.filter(expanded, &String.starts_with?(&1, "  ")) == Enum.map(1..6, &"  #{&1}")
      refute Enum.any?(expanded, &String.contains?(&1, "more"))

      cut_out = Message.cut_result(Enum.map_join(1..20_000, "\n", &"line #{&1}"))
      cut_vm = view_model([{:tool, call, line, Message.tool_result(call, {:ok, cut_out})}])
      cut_short = texts(cut_vm)
      assert Enum.any?(cut_short, &String.contains?(&1, "[cut to"))
      assert Enum.any?(cut_short, &String.contains?(&1, "more lines"))
      cut_full = texts(ViewModel.toggle_expanded(cut_vm))
      assert "  [… cut …]" in cut_full and "  line 1" in cut_full and "  line 20000" in cut_full
      refute "  line 10000" in cut_full
      refute Enum.any?(cut_full, &String.contains?(&1, "more lines"))

      # Control characters (ESC, BEL, TAB, CR, U+009B CSI) never reach terminal.
      ctrl_res = Message.tool_result(call, {:ok, "\e]0;evil\a\e[2Jcol1\tcol2\r"})

      ctrl_texts =
        texts(view_model([Message.user("hi\e[31m there"), {:tool, call, line, ctrl_res}]))

      assert "▌ hi[31m there" in ctrl_texts
      assert "  ]0;evil[2Jcol1  col2" in ctrl_texts
      refute Enum.any?(ctrl_texts, &String.contains?(&1, "\e"))

      csi_res = Message.tool_result(call, {:ok, <<"a", 0x9B::utf8, "[2Jb">>})
      assert "  a[2Jb" in texts(view_model([{:tool, call, line, csi_res}]))

      # Transcript renders width-bounded lines with tool cells and streaming text.
      ls_call = %Message.ToolCall{id: "c", name: "bash", arguments: %{"command" => "ls -la"}}
      ls_res = Message.tool_result(ls_call, {:ok, "a\nb\nc\nd\ne\nf"})

      vm = %{
        view_model([
          Message.user("hello world"),
          {:tool, ls_call, Helyx.TUI.CallLine.line(ls_call), ls_res}
        ])
        | streaming: [%Message.Text{text: String.duplicate("s", 35)}]
      }

      bounded = texts(vm, 30)
      assert "▌ hello world" in bounded
      assert Enum.any?(bounded, &String.starts_with?(&1, "⚙ bash"))
      assert "  … 2 more lines (ctrl+o to" in bounded
      assert String.duplicate("s", 30) in bounded and String.duplicate("s", 5) in bounded
      assert Enum.all?(bounded, &(String.length(&1) <= 30))
    end

    test "wraps ASCII, combining marks, CJK, emoji, ZWJ/flags, zero-width, edge widths, and draws in full" do
      assert wrapped(String.duplicate("a", 7), 5) == ["aaaaa", "aa"]

      assert wrapped(String.duplicate("e\u0301", 7), 5) == [
               String.duplicate("e\u0301", 5),
               String.duplicate("e\u0301", 2)
             ]

      assert wrapped("日本語日本", 5) == ["日本", "語日", "本"]
      assert wrapped("a日本語", 5) == ["a日本", "語"]
      assert wrapped("한글ｆ", 4) == ["한글", "ｆ"]

      for glyph <- ["\u2764\uFE0F", "✅", "👍"] do
        assert wrapped(String.duplicate(glyph, 3), 5) == [String.duplicate(glyph, 2), glyph]
      end

      for glyph <- ["👍🏽", "👨\u200D👩\u200D👧", "🇮🇳"] do
        assert wrapped(String.duplicate(glyph, 3), 5) == [glyph, glyph, glyph]
      end

      assert wrapped(String.duplicate("👍🏽", 3), 8) == ["👍🏽👍🏽", "👍🏽"]
      assert wrapped("abcde\u200B", 5) == ["abcde\u200B"]
      assert wrapped("日本", 1) == ["日", "本"]
      assert wrapped("ab", 0) == ["a", "b"]
      assert wrapped("", 5) == [""]
      assert wrapped("", 0) == [""]

      # ExRatatui draws every wrapped row in full without clipping.
      text = "a日本語ｆ한글👍🏽❤\uFE0F✅🇮🇳👨\u200D👩\u200D👧e\u0301⚡zक्षिस्त्रीநிกำｶﾞ🟠〈䷀z"

      for width <- 4..11 do
        rows = Enum.reject(wrapped(text, width), &(&1 == ""))
        drawn = rows |> draw(width) |> String.replace(" ", "")
        assert drawn == Enum.join(rows, "\n"), "width #{width}"
      end
    end
  end

  describe "scrollback" do
    # 24x10 leaves 5 transcript rows of 20 columns; each message is 1 row plus 1 empty row.
    defp size, do: Process.get(:terminal_size, {24, 10})

    defp resize(state, new_size) do
      Process.put(:terminal_size, new_size)
      {:noreply, state} = TUI.handle_event(%ExRatatui.Event.Resize{}, state)
      state
    end

    defp scroll_state(core, count) do
      :ok = Fake.script(core, "scroll", [["ok"]])
      {:ok, session} = Helyx.Test.SavedSession.start(core, "fake/scroll")
      state = mount!(session: session, terminal_size_fn: &size/0)
      Enum.reduce(1..count//1, state, &say(&2, "m#{&1}"))
    end

    defp say(state, text), do: fold(state, :message_end, %{message: Message.user(text)})

    defp screen(state) do
      {width, height} = size()
      [{%Paragraph{text: lines}, _rect} | _] = TUI.render(state, %{width: width, height: height})
      line_texts(lines)
    end

    defp frame_text(state) do
      terminal = ExRatatui.init_test_terminal(24, 10)
      :ok = ExRatatui.draw(terminal, TUI.render(state, %{width: 24, height: 10}))
      ExRatatui.get_buffer_content(terminal)
    end

    defp mouse(state, kind, x, y, button \\ "left") do
      ExUnit.CaptureIO.with_io(fn ->
        TUI.handle_event(%Mouse{kind: kind, button: button, x: x, y: y}, state)
      end)
    end

    defp wheel(state, kind) do
      {{:noreply, state}, ""} = mouse(state, kind, 5, 2, "")
      state
    end

    test "PgUp/PgDn, bounds, Home/End, sent prompt, screen height, wide glyphs, and no-size behavior",
         %{core: core} do
      state = scroll_state(core, 10)
      assert screen(state) == ["▌ m9", "▌ m10"]
      refute status_text(state) =~ "scrolled"

      # PgUp holds view on new output; PgDn steps back to newest.
      up = press(state, "page_up")
      assert screen(up) == ["▌ m6", "▌ m7", "▌ m8"]
      assert status_text(up) =~ "scrolled"
      with_new = say(up, "new")
      assert screen(with_new) == ["▌ m6", "▌ m7", "▌ m8"]
      mid = press(with_new, "page_down")
      assert screen(mid) == ["▌ m9", "▌ m10"] and status_text(mid) =~ "scrolled"
      bottom = press(mid, "page_down")
      assert screen(bottom) == ["▌ m10", "▌ new"] and not (status_text(bottom) =~ "scrolled")

      # Offset clamps at first row and symmetric PgDn returns.
      six = scroll_state(core, 6)
      clamped = Enum.reduce(1..50, six, fn _, acc -> press(acc, "page_up") end)
      assert screen(clamped) == ["▌ m1", "▌ m2", "▌ m3"]
      returned = clamped |> press("page_down") |> press("page_down")
      assert {returned.scroll, screen(returned)} == {nil, ["▌ m5", "▌ m6"]}

      # 4 or 5 rows fit one screen (no scroll); 6 rows scroll.
      two = scroll_state(core, 2)
      assert press(two, "page_up").scroll == nil and press(two, "page_down").scroll == nil
      five = core |> scroll_state(0) |> say(String.duplicate("a", 30)) |> say("b")
      assert press(five, "page_up").scroll == nil
      assert press(scroll_state(core, 3), "page_up").scroll == {0, 0}

      # Home/End move scroll when composer empty, move cursor when composer has text.
      top = press(state, "home")
      assert {top.scroll, screen(top)} == {{0, 0}, ["▌ m1", "▌ m2", "▌ m3"]}
      assert press(top, "end").scroll == nil
      assert press(top, "end", ["ctrl"]).scroll == {0, 0}
      typed = top |> press("a") |> press("b") |> press("home")
      assert {typed.scroll, ExRatatui.textarea_cursor(typed.composer.input)} == {{0, 0}, {0, 0}}
      typed = press(typed, "end")
      assert {typed.scroll, ExRatatui.textarea_cursor(typed.composer.input)} == {{0, 0}, {0, 2}}
      ExRatatui.textarea_set_value(state.composer.input, "")
      assert press(two, "home").scroll == nil

      # Wide glyphs wrap without exceeding width.
      wide_state = core |> scroll_state(0) |> say(String.duplicate("語", 59)) |> say("end")
      wide_up = press(wide_state, "page_up")
      row = "▌ " <> String.duplicate("語", 9)
      assert {wide_up.scroll, screen(wide_up)} == {{0, 0}, List.duplicate(row, 5)}
      wide_down = press(wide_up, "page_down")

      assert {wide_down.scroll, screen(wide_down)} ==
               {nil, [row, "▌ " <> String.duplicate("語", 5), "▌ end"]}

      # Sent prompt returns to newest output.
      sent = up |> press("h") |> press("enter")
      assert sent.scroll == nil
      assert drain(sent).scroll == nil

      # Screen height is height - 5 (minimum 1).
      for {height, rows} <- [{7, 2}, {6, 1}, {5, 1}, {4, 1}, {0, 1}] do
        Process.put(:terminal_size, {24, height})
        assert press(state, "page_up").scroll == {div(20 - 2 * rows, 2), rem(20 - 2 * rows, 2)}
      end

      # No terminal size returns to newest on events and scroll keys.
      Process.put(:terminal_size, {:error, :no_tty})
      assert say(up, "new").scroll == nil
      assert press(state, "page_up").scroll == nil
      assert press(up, "page_up").scroll == nil
      assert press(up, "page_down").scroll == nil
    end

    test "ctrl+o toggles expanded tool results and handles collapse anchoring", %{core: core} do
      call = %Message.ToolCall{id: "c", name: "bash", arguments: %{}}
      result = Message.tool_result(call, {:ok, Enum.map_join(1..8, "\n", &"o#{&1}")})
      tool = {:tool, call, Helyx.TUI.CallLine.line(call), result}
      state = scroll_state(core, 0)
      state = %{state | vm: %{state.vm | cells: :array.from_list([tool, Message.user("m1")])}}
      ctrl_o = &press(&1, "o", ["ctrl"])

      refute state.vm.expanded?
      assert screen(state) == ["  … 4 more lines", "(ctrl+o to expand)", "▌ m1"]
      expanded = ctrl_o.(state)
      assert {expanded.scroll, screen(expanded)} == {nil, ["  o7", "  o8", "▌ m1"]}
      assert ctrl_o.(expanded).vm == state.vm
      assert say(expanded, "m2").vm.expanded?

      top = expanded |> press("home") |> press("page_down")
      assert {top.scroll, screen(top)} == {{0, 5}, ["  o5", "  o6", "  o7", "  o8"]}
      short = ctrl_o.(top)
      assert {short.scroll, screen(short)} == {nil, screen(state)}

      for kind <- ["repeat", "release"] do
        key = %Key{code: "o", kind: kind, modifiers: ["ctrl"]}
        assert TUI.handle_event(key, state) == {:noreply, state}
      end

      {{:noreply, selected}, ""} = mouse(top, "down", 2, 1)
      {{:noreply, selected}, ""} = mouse(selected, "drag", 5, 3)
      {{:noreply, _, render?: false}, copy} = mouse(selected, "up", 5, 3)
      assert copy == "\e]52;c;" <> Base.encode64("  o6\n  o7\n  o8") <> "\a"
      assert ctrl_o.(selected).selection == nil

      # Collapse removing current row anchors view at its tool cell; surviving row stays.
      many = %{
        state
        | vm: %{
            state.vm
            | cells: :array.from_list([tool | Enum.map(1..5, &Message.user("m#{&1}"))])
          }
      }

      deep = many |> ctrl_o.() |> press("home") |> press("page_down") |> wheel("scroll_down")
      assert {deep.scroll, hd(screen(deep))} == {{0, 8}, "  o8"}
      collapsed = ctrl_o.(deep)

      assert {collapsed.scroll, tl(screen(collapsed))} ==
               {{0, 0}, ["  o1", "  o2", "  o3", "  o4"]}

      assert ctrl_o.(press(collapsed, "page_down")).scroll == {0, 5}
    end

    test "Ctrl+F search replaces composer without aborting on Escape and preserves other key rules",
         %{core: core} do
      state = core |> scroll_state(10) |> press("x") |> press("f", ["ctrl"])
      assert frame_text(state) =~ "find:"

      state = state |> press("m") |> press("3")
      assert screen(state) == ["▌ m3", "▌ m4", "▌ m5"]
      assert status_text(state) =~ "scrolled"

      assert Enum.any?(TUI.render(state, %{width: 24, height: 10}), fn {widget, rect} ->
               match?(%Block{style: %{bg: :yellow}}, widget) and rect.x == 4 and rect.y == 0
             end)

      state = press(state, "page_up")
      assert screen(state) == ["▌ m1", "▌ m2", "▌ m3"]
      state = press(state, "enter")
      assert state.search.note == "no older match"

      :erlang.trace(self(), true, [:procs])
      closed = press(state, "esc")
      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}
      :erlang.trace(self(), false, [:procs])
      refute_received {:trace, _, :spawn, _, _}

      assert {closed.search, screen(closed), value(closed)} ==
               {nil, ["▌ m1", "▌ m2", "▌ m3"], "x"}

      refute frame_text(closed) =~ "find:"

      # Search line takes tall composer's rows; wheel, Ctrl+O, Ctrl+C, and mouse keep their rules.
      tall =
        Enum.reduce(
          ~w(a b c d),
          scroll_state(core, 10),
          &(&2 |> press(&1) |> press("j", ["ctrl"]))
        )

      tall = press(tall, "page_up")
      before = screen(tall)
      open = press(tall, "f", ["ctrl"])
      assert {open.scroll, screen(open)} == {tall.scroll, before}

      matched = open |> press("m") |> press("9")
      assert screen(matched) == ["▌ m9"]
      assert screen(press(matched, "esc")) == ["▌ m9"]
      assert wheel(matched, "scroll_up").scroll != matched.scroll
      expanded = press(matched, "o", ["ctrl"])
      assert {expanded.vm.expanded?, expanded.search} == {true, matched.search}

      cleared = press(matched, "c", ["ctrl"])
      assert {value(cleared), cleared.search} == {"", matched.search}
      assert {:stop, _} = ctrl_c(cleared)
      assert {{:noreply, %{selection: %Selection{}}}, ""} = mouse(matched, "down", 5, 0)
    end

    test "mouse wheel, OSC 52 drag copy, reason clearing, quit isolation, and zero-row transcript",
         %{core: core} do
      state = scroll_state(core, 10)

      # Wheel moves 3 rows; no-op wheel draws no frame.
      up = wheel(state, "scroll_up")
      assert screen(up) == ["▌ m7", "▌ m8", "▌ m9"] and status_text(up) =~ "scrolled"
      down = wheel(up, "scroll_down")
      assert {down.scroll, screen(down)} == {nil, ["▌ m9", "▌ m10"]}
      assert {{:noreply, ^down, render?: false}, ""} = mouse(down, "scroll_down", 5, 2, "")

      top = Enum.reduce(1..10, down, fn _, acc -> press(acc, "page_up") end)
      assert {{:noreply, ^top, render?: false}, ""} = mouse(top, "scroll_up", 5, 2, "")
      short = scroll_state(core, 2)
      assert {{:noreply, ^short, render?: false}, ""} = mouse(short, "scroll_up", 5, 2, "")

      # Drag copies with OSC 52; moved/up no-op draw no frame; resize clears selection.
      {{:noreply, sel}, ""} = mouse(state, "down", 4, 1)
      {{:noreply, sel}, ""} = mouse(sel, "drag", 6, 3)
      {{:noreply, ^sel, render?: false}, seq} = mouse(sel, "up", 6, 3)
      assert seq == "\e]52;c;" <> Base.encode64("m9\n\nm10") <> "\a"

      marks =
        for {%Block{style: %{modifiers: [:reversed]}}, rect} <-
              TUI.render(sel, %{width: 24, height: 10}),
            do: rect

      assert length(marks) == 3
      assert {{:noreply, ^sel, render?: false}, ""} = mouse(sel, "moved", 3, 3, "")
      assert resize(sel, {30, 10}).selection == nil
      Process.put(:terminal_size, {24, 10})

      # Any mouse button press clears reason and draws.
      rejected = %{sel | vm: ViewModel.reject(sel.vm, "not copied: over 75 KB")}

      for {button, x, y} <- [{"left", 0, 0}, {"left", 5, 7}, {"right", 5, 2}],
          selection <- [rejected.selection, nil] do
        assert {{:noreply, %{vm: %{reason: nil}}}, ""} =
                 mouse(%{rejected | selection: selection}, "down", x, y, button)
      end

      # Mouse events neither arm nor disarm quit.
      armed = press(short, "c", ["ctrl"])
      assert armed.quit != nil

      for {kind, button} <- [{"down", "left"}, {"up", "left"}, {"scroll_up", ""}, {"moved", ""}] do
        {answer, _copy} = mouse(armed, kind, 4, 1, button)
        assert elem(answer, 1).quit == armed.quit
      end

      {{:noreply, unarmed}, ""} = mouse(short, "down", 4, 1)
      assert unarmed.quit == nil

      # Zero transcript rows: drag copies nothing.
      Process.put(:terminal_size, {24, 4})
      zero = press(state, "page_up")
      assert zero.scroll != nil

      for {kind, x, y} <- [{"down", 4, 0}, {"drag", 6, 0}, {"up", 6, 0}], reduce: zero do
        acc ->
          {answer, ""} = mouse(acc, kind, x, y)
          elem(answer, 1)
      end
    end

    test "resize clamping, composer-height shrinking, notice/failure inside open message, and wider terminal",
         %{core: core} do
      # Resize keeps row within its cell.
      long = core |> scroll_state(0) |> say(String.duplicate("word ", 200))
      long = Enum.reduce(1..30, long, &say(&2, "m#{&1}"))
      long = Enum.reduce(1..13, long, fn _, acc -> press(acc, "page_up") end)
      assert {0, row} = long.scroll
      assert row > 20

      wide = resize(long, {204, 9})
      assert {idx, wide_row} = wide.scroll
      assert idx > 0 and wide_row < 2 and length(screen(wide)) in 2..3

      # Wider terminal never leaves screen empty.
      Process.put(:terminal_size, {24, 10})
      nonempty = core |> scroll_state(0) |> say(String.duplicate("word ", 60)) |> press("page_up")
      assert {0, _} = nonempty.scroll
      widened = resize(nonempty, {204, 9})
      assert widened.scroll == nil and screen(widened) != []

      # Composer height change checks scroll position.
      Process.put(:terminal_size, {24, 10})
      s10 = scroll_state(core, 10)

      tall =
        Enum.reduce(1..3, s10, fn _, acc -> press(acc, "j", ["ctrl"]) end) |> press("page_up")

      assert {_i, _r} = tall.scroll
      tall = press(tall, "backspace")
      assert {_i, _r} = tall.scroll
      assert press(tall, "backspace").scroll == nil

      # Small terminal shrinks composer so drawn screen matches scroll screen.
      Process.put(:terminal_size, {24, 12})
      ExRatatui.textarea_set_value(s10.composer.input, "")
      big_comp = Enum.reduce(1..8, s10, fn _, acc -> press(acc, "j", ["ctrl"]) end)
      [{_, tr}, {_, co}, _mark, _status] = TUI.render(big_comp, %{width: 24, height: 12})
      assert {tr.height, co.height} == {1, 9}
      assert screen(press(big_comp, "page_up")) == ["▌ m10"]

      for {height, rows} <- [{7, {1, 4}}, {6, {1, 3}}, {5, {0, 3}}] do
        [{_, t_rect}, {_, c_rect}, _mark, _] = TUI.render(big_comp, %{width: 24, height: height})
        assert {t_rect.height, c_rect.height} == rows
      end

      # Notice or failed turn while scrolled in open assistant message preserves view row.
      Process.put(:terminal_size, {24, 10})
      text = Enum.map_join(1..40, "\n", &"line#{&1}")

      open_msg =
        core
        |> scroll_state(1)
        |> fold(:message_start, %{message: %Message{role: :assistant, content: []}})
        |> fold(:message_update, %{text_delta: text})
        |> press("page_up")
        |> press("page_up")

      assert {1, open_row} = open_msg.scroll
      assert screen(open_msg) == Enum.map(27..31, &"line#{&1}")
      assert (open_msg |> paste("/model") |> press("enter")).scroll == {2, open_row - 3}

      for {stop, data} <- [
            aborted: %{outcome: :aborted},
            error: %{outcome: :error, error: "boom"}
          ] do
        message = %Message{
          role: :assistant,
          content: [%Message.Text{text: text}],
          stop_reason: stop
        }

        ended =
          open_msg
          |> fold(:message_end, %{message: message})
          |> fold(:turn_end, data)
          |> branch_reply()

        assert ended.scroll == open_msg.scroll
        assert screen(ended) == screen(open_msg)
        assert status_text(ended) =~ "scrolled"
      end
    end

    test "a frame before the Resize event wraps only the cells on the screen", %{core: core} do
      state = core |> scroll_state(0) |> say(String.duplicate("a", 8_000))
      state = Enum.reduce(1..100, state, &say(&2, "m#{&1}"))
      state = Enum.reduce(1..61, state, fn _, acc -> press(acc, "page_up") end)
      assert {0, row} = state.scroll
      assert row > 200

      Process.put(:terminal_size, {204, 9})
      state = press(state, "x")
      assert {0, ^row} = state.scroll

      sz = size()

      render =
        spawn_link(fn ->
          Process.put(:terminal_size, sz)
          receive do: ({:go, test} -> send(test, {:rows, screen(state)}))
          receive do: (:stop -> :ok)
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

      assert wraps in 1..5
      assert rows == ["▌ m1", "▌ m2"]
    end
  end

  describe "slash commands (/model, /compact, /help)" do
    defp fold_model_change(state) do
      assert_receive {:helyx_event, sub, %Event{type: :model_change} = event}
      {:noreply, state} = TUI.handle_info({:helyx_event, sub, event}, state)
      state
    end

    defp last_answer(state), do: Message.text(List.last(ViewModel.cells(state.vm)))

    defp last_prompt(state) do
      state.vm
      |> ViewModel.cells()
      |> Enum.filter(&match?(%Message{role: :user}, &1))
      |> List.last()
      |> Message.text()
    end

    test "/model switches providers, rejects invalid refs, and enforces byte/whitespace rules",
         %{core: core} do
      # Rejected refs show notice (<80 bytes), keep composer, and emit no event.
      stay = mounted(core, "stay", [])

      for {text, notice} <- [
            {"/model nope/any", "unknown provider: nope"},
            {"/model fake", "invalid model ref"},
            {"/model fake/" <> String.duplicate("m", 252), "invalid model ref"},
            {"/model", "usage: /model"},
            {"/model fake/a b", "invalid model ref"},
            {"/model\u00A0fake/a\u00A0b", "invalid model ref"},
            {"/model \u00A0 ", "usage: /model"},
            {"/model fake/a\u200Bb", "invalid model ref"},
            {"/model fake/ab\u200B", "invalid model ref"}
          ] do
        ExRatatui.textarea_set_value(stay.composer.input, "")
        stay = submit(stay, text)
        assert {:notice, shown} = List.last(ViewModel.cells(stay.vm))
        assert shown =~ notice and byte_size(shown) < 80
        assert value(stay) == text
        assert status_text(stay) =~ "fake/stay"
        assert snapshot(stay, core).model == "fake/stay"
      end

      refute_received {:helyx_event, _sub, _event}
      assert_no_event(stay, core)

      # Valid switch to other provider and back, including leading/invisible whitespace after command word.
      state = mounted(core, "switch", [["from fake"]])
      assert status_text(state) =~ "fake/switch"
      state = state |> submit("/model other/any") |> fold_model_change()
      assert value(state) == "" and status_text(state) =~ "other/any"
      assert List.last(ViewModel.cells(state.vm)) == {:infos, ["model: other/any"]}
      assert snapshot(state, core).model == "other/any"

      state = state |> submit("hi") |> drain()
      assert last_answer(state) == "from other"

      state = state |> submit("  /model \u00A0 fake/switch ") |> fold_model_change()
      assert status_text(state) =~ "fake/switch"
      state = state |> submit("hi") |> drain()
      assert last_answer(state) == "from fake"

      for text <- ["/model\u200Bother/any", "\u2003 /model\u180E other/any"] do
        :ok = Session.set_model(core_session(state, core), "fake/switch")
        state = fold_model_change(state)
        state = state |> submit(text) |> fold_model_change()
        assert value(state) == "" and snapshot(state, core).model == "other/any"
      end

      # Lines without separator or with lookalike/invisible/homoglyph bytes are sent as messages.
      plain_lines = [
        "/models are fun",
        "/model-x",
        "see /model",
        "/mo\u200Bdel other/any",
        "\u3164/model other/any",
        "\uFEFF/model other/any",
        "\u2060 /model other/any",
        "/mo\u0434el other/any"
      ]

      plain = mounted(core, "plain", Enum.map(plain_lines, fn _ -> ["ok"] end))

      Enum.reduce(plain_lines, plain, fn text, acc ->
        ExRatatui.textarea_set_value(acc.composer.input, "")
        acc = acc |> submit(text) |> drain()
        assert value(acc) == "" and last_prompt(acc) == text and last_answer(acc) == "ok"
        assert snapshot(acc, core).model == "fake/plain"
        assert_no_event(acc, core)
        acc
      end)
    end

    test "/model during a turn is never queued with Enter or Alt+Enter", %{core: core} do
      call = %Message.ToolCall{id: "c", name: "slow", arguments: %{"ms" => 60_000, "text" => "x"}}
      state = core |> mounted("busy", [[call]]) |> submit("go")

      assert_receive {:helyx_event, _sub,
                      %Event{type: :message_end, data: %{message: %{role: :assistant}}}}

      for {text, model} <- [{"/model other/any", "other/any"}, {"/model fake/busy", "fake/busy"}] do
        state = paste(state, text)
        press(state, "enter", if(model == "other/any", do: ["alt"], else: []))
        assert_receive {:helyx_event, _sub, %Event{type: :model_change, data: %{model: ^model}}}
        assert value(state) == ""
      end

      state = state |> paste("/model nope/x") |> press("enter", ["alt"])
      assert {:notice, "unknown provider: nope"} = List.last(ViewModel.cells(state.vm))
      assert value(state) == "/model nope/x"
      refute_received {:helyx_event, _sub, %Event{type: :queue_update}}
      assert %{steers: 0, follow_ups: 0} = snapshot(state, core).queue

      :ok = Session.abort(core_session(state, core))
    end

    test "/compact and /help handle valid invocations, size/usage errors, and non-command prefixes",
         %{core: core} do
      # /help and /help with arg emit no session events; /compact over 4 MiB emits no session events.
      state = mounted(core, "cmds", [["ok"], ["ok"]])
      cells = ViewModel.cells(state.vm)

      state = submit(state, " /help ")
      assert value(state) == ""
      assert [{:infos, [help]}] = ViewModel.cells(state.vm) -- cells

      for text <- [
            "/model provider/model",
            "/compact [instructions]",
            "/new",
            "/resume",
            "/help",
            "Alt+Enter",
            "Escape",
            "PgUp",
            "Ctrl+O",
            "Ctrl+F",
            "Ctrl+C"
          ],
          do: assert(help =~ text)

      state = submit(state, "/help me")
      assert {:notice, "usage: /help"} = List.last(ViewModel.cells(state.vm))
      assert value(state) == "/help me"

      ExRatatui.textarea_set_value(state.composer.input, "")
      huge = "/compact " <> String.duplicate("a", Session.max_text_bytes() + 1)
      state = submit(state, huge)
      assert {:notice, "not sent: over 4 MiB"} = List.last(ViewModel.cells(state.vm))
      assert value(state) == huge

      refute_received {:helyx_event, _sub, _event}
      assert_no_event(state, core)

      # /compact clears composer and triggers harness compaction notice.
      ExRatatui.textarea_set_value(state.composer.input, "")
      state = submit(state, "/compact keep the plan")
      assert value(state) == ""
      state = drain(state)

      assert {:notice, "this provider keeps no history" <> _} =
               List.last(ViewModel.cells(state.vm))

      refute Enum.any?(ViewModel.cells(state.vm), &match?(%Message{}, &1))

      # Longer words (/compactly, /helpful) are sent as plain messages.
      Enum.reduce(["/compactly", "/helpful"], state, fn word, acc ->
        before = ViewModel.cells(acc.vm)
        acc = acc |> submit(word) |> drain()
        assert value(acc) == ""

        assert [%Message{role: :user} = prompt, %Message{role: :assistant} = reply] =
                 ViewModel.cells(acc.vm) -- before

        assert {Message.text(prompt), Message.text(reply)} == {word, "ok"}
        acc
      end)
    end
  end

  describe "multiline composer" do
    defp composer_height(state) do
      [_transcript, {_widget, %Rect{height: height}}, _mark, _status] =
        TUI.render(state, %{width: 40, height: 30})

      height
    end

    defp lines(count), do: Enum.map_join(1..count, "\n", &"l#{&1}\tx")

    defp marker(id, lines), do: "[Pasted text ##{id}, #{lines} lines]\u0001"

    test "Ctrl+J/Shift+Enter newlines, 8-line height cap, and <=5 line paste cleaning",
         %{core: core} do
      state = mounted(core, "lines", [["ok"]])
      assert composer_height(state) == 3

      # Grows to 8 visible lines (height 10 with border) and caps there.
      grown = Enum.reduce(1..6, state, fn _, acc -> press(acc, "j", ["ctrl"]) end)
      assert composer_height(grown) == 9
      grown = press(grown, "j", ["ctrl"])
      assert composer_height(grown) == 10
      grown = press(grown, "j", ["ctrl"])

      assert ExRatatui.textarea_line_count(grown.composer.input) == 9 and
               composer_height(grown) == 10

      # Ctrl+J and Shift+Enter add newlines; Enter sends all.
      ExRatatui.textarea_set_value(state.composer.input, "")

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
      assert Message.text(prompt) == "a\nb\nc"

      # <=5 lines paste inline (counting newlines, not bytes; CR/CRLF normalized; control chars dropped).
      for count <- [4, 5] do
        ExRatatui.textarea_set_value(state.composer.input, "")
        p = paste(state, lines(count))
        assert value(p) == lines(count) and p.composer.pastes == %{}
      end

      ExRatatui.textarea_set_value(state.composer.input, "")
      wide = Enum.map_join(1..5, "\n", fn _ -> "日本語\t🙂é" end)
      p_wide = paste(state, wide)
      assert value(p_wide) == wide
      assert Map.keys(paste(p_wide, wide <> "\nü").composer.pastes) == [marker(1, 6)]

      ExRatatui.textarea_set_value(state.composer.input, "")
      p_crlf = paste(state, "a\r\nb\rc\nd\ne\n")
      assert value(p_crlf) == "a\nb\nc\nd\ne\n" and p_crlf.composer.pastes == %{}

      ExRatatui.textarea_set_value(state.composer.input, "")
      assert value(paste(state, "a\e[31mb\u009Bc")) == "a[31mbc"
    end

    test "long paste markers expand on send, delete atomically, resist forgery, and act as one unit",
         %{core: core} do
      # Multi-paste expansion, id reset on send, and 2-digit id / 3-digit count backspace.
      state = mounted(core, "long", [["ok"], ["ok"], ["ok"], ["ok"]])
      big = lines(6) <> "\n"
      state = state |> press("é") |> paste(big) |> press("!") |> paste("ü\n" <> lines(19))
      assert value(state) == "é" <> marker(1, 6) <> "!" <> marker(2, 20)
      state = state |> press("enter") |> drain()
      assert Message.text(hd(ViewModel.cells(state.vm))) == "é" <> big <> "!ü\n" <> lines(19)
      assert state.composer.pastes == %{}

      state = paste(state, lines(6))
      assert value(state) == marker(1, 6)
      state = Enum.reduce(2..10, state, fn _, acc -> paste(acc, lines(6)) end)
      state = state |> paste(lines(100)) |> press("backspace")
      assert String.ends_with?(value(state), marker(10, 6))
      assert String.ends_with?(value(press(state, "backspace")), marker(9, 6))

      # Deleted marker drops paste and allocates next id.
      state = %{state | composer: Helyx.TUI.Composer.new()}
      state = state |> paste(lines(6)) |> paste(lines(7)) |> press("left") |> press("backspace")
      assert value(state) == marker(2, 7) and Map.keys(state.composer.pastes) == [marker(2, 7)]
      state = state |> press("end") |> paste(lines(8))
      assert value(state) == marker(2, 7) <> marker(3, 8)
      state = state |> press("enter") |> drain()
      assert Message.text(Enum.at(ViewModel.cells(state.vm), 2)) == lines(7) <> lines(8)

      # Only real markers expand; typed/pasted lookalikes and U+0001 cannot forge markers.
      look = "[Pasted text #1, 6 lines]"
      state = paste(state, lines(6))
      state = Enum.reduce(String.graphemes(look), state, &press(&2, &1))

      state =
        state
        |> paste(" " <> look)
        |> press("x")
        |> press("backspace")
        |> press("enter")
        |> drain()

      assert Message.text(Enum.at(ViewModel.cells(state.vm), 4)) ==
               lines(6) <> look <> " " <> look

      state = state |> paste(lines(6)) |> press("a", ["ctrl"]) |> press("e", ["ctrl"])
      state = state |> press("\u0001") |> paste(look <> "\u0001")
      assert value(state) == marker(1, 6) <> look
      state = state |> press("enter") |> drain()
      assert Message.text(Enum.at(ViewModel.cells(state.vm), 6)) == lines(6) <> look

      # Marker behaves as one unit for Backspace, Up/Down, Delete, Left/Right, and trailing ZWSP.
      u = mounted(core, "unit", [])
      u = u |> press("ß") |> paste(lines(7)) |> press("x") |> press("backspace")
      assert value(u) == "ß" <> marker(1, 7)
      u = press(u, "backspace")
      assert value(u) == "ß"

      ExRatatui.textarea_set_value(u.composer.input, "")
      u = u |> press("a") |> press("b") |> press("c") |> press("j", ["ctrl"]) |> paste(lines(6))
      up_down = &(&1 |> press("up") |> press("down"))
      u = u |> up_down.() |> press("x")
      assert value(u) == "abc\n" <> marker(2, 6) <> "x"
      u = u |> up_down.() |> paste("p") |> up_down.() |> press("j", ["ctrl"])
      assert value(u) == "abc\n" <> marker(2, 6) <> "\npx"
      u = u |> press("right") |> press("up") |> press("backspace")
      assert value(u) == "abc\n\npx"

      ExRatatui.textarea_set_value(u.composer.input, "")

      u =
        u
        |> press("a")
        |> paste(lines(6))
        |> press("z")
        |> press("home")
        |> press("right")
        |> press("delete")

      assert value(u) == "az"
      u = u |> press("j", ["ctrl"]) |> paste(lines(6)) |> up_down.() |> press("delete")
      assert value(u) == "a\nz"

      ExRatatui.textarea_set_value(u.composer.input, "")

      u =
        u
        |> press("q")
        |> paste(lines(6))
        |> press("r")
        |> press("left")
        |> press("left")
        |> press("p")

      assert value(u) == "qp" <> marker(5, 6) <> "r"
      assert value(u |> press("right") |> press("s")) == "qp" <> marker(5, 6) <> "sr"

      ExRatatui.textarea_set_value(u.composer.input, "")

      u =
        u
        |> press("x")
        |> paste(lines(6))
        |> press("\u200b")
        |> press("home")
        |> press("right")
        |> press("right")
        |> press("y")

      assert value(u) == "x" <> marker(6, 6) <> "y\u200b"
      assert value(u |> press("home") |> press("right") |> press("delete")) == "xy\u200b"
    end

    test "pasted tab/newline /model separators and draft restoration after recalled send or switch",
         %{core: core} do
      # Tab indents; pasted tab/newline separate /model; trailing text on new line rejects.
      tab = mounted(core, "tab", [["ok"]])
      tab = press(tab, "tab")
      assert value(tab) != ""
      ExRatatui.textarea_set_value(tab.composer.input, "")

      for {text, model} <- [
            {"/model\tother/any", "other/any"},
            {"/model\nfake/r", "fake/r"},
            {"/model fake/q\n", "fake/q"}
          ] do
        tab = tab |> paste(text) |> press("enter")
        assert_receive {:helyx_event, _sub, %Event{type: :model_change, data: %{model: ^model}}}
        assert value(tab) == ""
      end

      tab = tab |> paste("/model fake/a\nhello") |> press("enter")
      assert {:notice, "invalid model ref" <> _} = List.last(ViewModel.cells(tab.vm))
      assert value(tab) == "/model fake/a\nhello"

      # Draft behind recalled prompt returns after send (#540) and after /model switch.
      back =
        core |> mounted("back", [["ok"], ["ok"], ["ok"], ["ok"]]) |> submit("first") |> drain()

      draft = "fix the flaky test" <> marker(1, 6)
      back = back |> paste("fix the flaky test") |> paste(lines(6))
      assert value(back) == draft

      back = back |> press("up") |> press("!") |> press("enter") |> drain()
      assert Message.text(Enum.at(ViewModel.cells(back.vm), 2)) == "!first"
      back = press(back, "x")
      assert value(back) == draft <> "x"

      back = back |> press("backspace") |> paste(lines(7))
      assert value(back) == draft <> marker(2, 7)
      back = back |> press("enter") |> drain()

      assert Message.text(Enum.at(ViewModel.cells(back.vm), 4)) ==
               "fix the flaky test" <> lines(6) <> lines(7)

      # Empty draft after send resets paste ids; Ctrl+C clears draft behind recall.
      back = back |> press("up") |> press("enter") |> drain()
      assert value(back) == ""
      back = paste(back, lines(6))
      assert value(back) == marker(1, 6)
      {:noreply, back} = back |> press("up") |> ctrl_c()
      assert value(back) == "" and value(press(back, "down")) == ""

      # Recalled prompt switching model restores draft (rejected switch does not).
      back = back |> paste("draft") |> press("up")
      ExRatatui.textarea_set_value(back.composer.input, "/model nope/any")
      back = press(back, "enter")
      assert {:notice, "unknown provider: nope"} = List.last(ViewModel.cells(back.vm))
      assert value(back) == "/model nope/any"

      ExRatatui.textarea_set_value(back.composer.input, "/model other/any")
      back = press(back, "enter")

      assert_receive {:helyx_event, _sub,
                      %Event{type: :model_change, data: %{model: "other/any"}}}

      assert value(back) == "draft" and back.composer.recall == nil
    end
  end
end
