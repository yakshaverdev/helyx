defmodule Helyx.TUI.SwitchTest do
  # /new and /resume (docs/features/tui-session-switch.md), driven through
  # the app callbacks: the test process is the TUI process.
  use ExUnit.Case, async: true

  alias ExRatatui.Event.{Key, Paste}
  alias ExRatatui.Widgets.List, as: Rows
  alias ExRatatui.Widgets.Paragraph
  alias Helyx.{Event, Message, Session, Store, TUI}
  alias Helyx.Provider.Fake
  alias Helyx.TUI.{Command, Composer, Link, SessionList, Switch, ViewModel}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    core = :"switch_core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: core,
       plugins: [Fake, Helyx.TUI.Test.Tool.Slow],
       sessions_dir: Path.join(dir, "sessions"),
       model: "fake/echo"}
    )

    %{core: core, dir: dir, opts: [cwd: dir]}
  end

  defp start(core, opts, model \\ "fake/echo"),
    do: Helyx.Sessions.start(core, model: model, cwd: opts[:cwd])

  defp saved(core, opts, text) do
    {:ok, session} = start(core, opts)
    {:ok, _snapshot, ref} = Session.subscribe(session)
    :ok = Session.prompt(session, text)
    assert_receive {:helyx_event, %Event{type: :turn_end}}, 5_000
    Helyx.Test.SessionFile.stop(session)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    session
  end

  # Stub terminal_size_fn (#730) and drain the mount git-branch task before events.
  defp mount!(session, opts) do
    opts = [session: Helyx.Test.TUIWire.link(session)] ++ opts
    {:ok, state} = TUI.mount(opts ++ [terminal_size_fn: fn -> {:error, :no_tty} end])
    branch_reply(state)
  end

  defp busy_state(core, opts) do
    call = %Message.ToolCall{id: "c", name: "slow", arguments: %{"ms" => 60_000, "text" => "x"}}
    :ok = Fake.script(core, "busy", [[call], ["done"]])
    {:ok, session} = start(core, opts, "fake/busy")
    state = mount!(session, opts)
    :ok = Session.prompt(session, "go")

    state =
      until(state, &match?(%{type: :message_end, data: %{message: %{role: :assistant}}}, &1))

    :ok = Session.follow_up(session, "queued")
    {session, state}
  end

  defp dummy_switch(target, attrs \\ []) do
    task = Task.async(fn -> :ok end)
    Task.await(task)
    struct!(Switch, [task: task, target: target] ++ attrs)
  end

  defp branch_reply(%{branch_ref: nil} = state), do: state

  defp branch_reply(%{branch_ref: ref} = state) do
    assert_receive {^ref, _branch} = reply
    info(reply, state)
  end

  defp info(msg, state) do
    {:noreply, state} = TUI.handle_info(msg, state)
    state
  end

  defp key(state, code, kind \\ "press", mods \\ []) do
    {:noreply, state} = TUI.handle_event(%Key{code: code, kind: kind, modifiers: mods}, state)
    state
  end

  defp type(state, text) do
    {:noreply, state} = TUI.handle_event(%Paste{content: text}, state)
    state
  end

  defp command(state, text), do: state |> type(text) |> key("enter")
  defp value(state), do: ExRatatui.textarea_get_value(state.composer.input)

  defp listed(%{list: %SessionList{task: %Task{ref: ref}}} = state) do
    assert_receive {^ref, _items} = answer, 5_000
    info(answer, state)
  end

  defp hold_start do
    test = self()
    spawn_link(fn -> hold_loop(test) end)
  end

  defp hold_loop(test) do
    receive do
      {:"$gen_call", _from, {:request, "start", _}} -> send(test, :start_held)
      {:"$gen_call", from, {:request, _, _}} -> GenServer.reply(from, :ok)
    end

    hold_loop(test)
  end

  defp finish(%{switch: nil} = state), do: state

  defp finish(%{switch: %Switch{task: %Task{ref: task}}} = state) do
    receive do
      {:helyx_event, _, _} = msg -> finish(info(msg, state))
      {:helyx_end, _, _} = msg -> finish(info(msg, state))
      {^task, _} = msg -> finish(info(msg, state))
    after
      5_000 -> flunk("the switch did not end")
    end
  end

  defp ev(type, sid, inst, seq, data),
    do: %Event{type: type, session_id: sid, instance_id: inst, turn_id: nil, seq: seq, data: data}

  defp until(state, match?) do
    assert_receive {:helyx_event, sub, %Event{} = event}, 5_000
    state = info({:helyx_event, sub, event}, state)
    if match?.(event), do: state, else: until(state, match?)
  end

  test "the commands take no argument" do
    assert Command.parse("/new") == {:new, ""}
    assert Command.parse(" /resume ") == {:resume, ""}
    assert Command.parse("/newer") == {:message, "/newer"}
    session = %Link{conn: nil, id: "s"}
    assert Command.parse("/new x") == {:usage, :new}
    assert Command.run(Command.parse("/new x"), session) == {:notice, "usage: /new"}
    assert Command.run(Command.parse("/resume x"), session) == {:notice, "usage: /resume"}
  end

  # ADR 0014, invariant 4: /new detaches without stopping the old session.
  test "/new detaches with the current model, keeps other clients live, and is reattachable",
       %{core: core, opts: opts} do
    {:ok, old} = start(core, opts)
    old_pid = Session.pid(old)
    state = mount!(old, opts)
    :ok = Session.set_model(old, "fake/other")
    state = until(state, &(&1.type == :model_change))
    old_sub = state.session_ref

    other = Helyx.Test.TUIWire.link(old)
    {:ok, _snapshot, other_sub} = Link.subscribe(other, [])

    # Ctrl+O persists across switch; search opened mid-switch closes at join.
    state = state |> key("o", "press", ["ctrl"]) |> command("/new")
    assert value(state) == ""
    state = key(state, "f", "press", ["ctrl"])
    assert state.search
    state = finish(state)

    assert state.vm.expanded?
    assert state.search == nil
    assert Process.alive?(old_pid)
    assert state.session.id != old.id
    assert state.vm.model == "fake/other"
    assert ViewModel.cells(state.vm) == [{:infos, ["new session"]}]
    assert {:ok, _} = Store.find(Helyx.Core.store(core), state.session.id)

    # Stale events from the detached subscription are ignored.
    stale = ev(:notice, old.id, state.vm.instance_id, 9, %{text: "old"})
    assert info({:helyx_event, old_sub, stale}, state) == state

    # Other client still gets events on the old session, and a later client can reattach.
    assert :ok = Link.send_text(other, "still here", false)
    assert_receive {:helyx_event, ^other_sub, %Event{session_id: id}}, 5_000
    assert id == old.id
    refute_received {:helyx_end, ^other_sub, _}
    assert {:ok, again, _} = Helyx.Sessions.resume(core, id: old.id)
    assert Session.pid(again) == old_pid
  end

  test "/new during a turn leaves the turn running, keeps draft/recall, and sends no text",
       %{core: core, opts: opts} do
    {old, state} = busy_state(core, opts)
    old_pid = Session.pid(old)

    state = state |> command("/new") |> type("draft") |> key("enter")
    assert state.vm.reason == "not sent: a switch runs"

    # Recall opened before join ends at join, keeping both draft and recalled prompt.
    state = key(state, "up")
    assert value(state) == "go"
    state = finish(state)

    assert state.composer.recall == nil
    assert value(state) == "draft\ngo"
    assert Composer.end_recall(state.composer) == state.composer
    assert Process.alive?(old_pid)
    refute state.session.id == old.id
  end

  test "a queue that comes back during a failed switch goes to the composer",
       %{core: core, opts: opts} do
    {_current, state} = busy_state(core, opts)
    link = state.session
    state = %{type(state, "draft") | switch: dummy_switch({:resume, "AAAAAAAAAAAA", nil})}

    state = state |> key("esc") |> until(&(&1.type == :queue_dropped))
    assert value(state) == "draft"
    state = Switch.done(state, {:error, :not_found})

    assert state.session == link
    assert value(state) == "queued\ndraft"
  end

  test "failed switch before session_end restores queue, then session_end exits the TUI",
       %{core: core, opts: opts} do
    {current, state} = busy_state(core, opts)
    switch = dummy_switch({:resume, "AAAAAAAAAAAA", nil})
    state = %{type(state, "draft") | switch: switch}
    sub = state.session_ref

    :ok = Helyx.Sessions.stop(current)
    assert_receive {:helyx_end, ^sub, :stopped} = ended, 5_000
    state = info({switch.task.ref, {:error, :not_found}}, state)

    assert state.switch == nil
    state = state |> until(&(&1.type == :turn_end)) |> branch_reply()
    assert state.busy == nil
    assert value(state) == "queued\ndraft"
    assert catch_exit(info(ended, state)) == {:session_down, :stopped}
  end

  test "session end during failed switch restores queue and starts /new; failed /new exits",
       %{core: core, opts: opts} do
    {:ok, current} = start(core, opts)
    state = current |> mount!(opts) |> type("draft")

    dropped =
      ev(:queue_dropped, current.id, state.vm.instance_id, 0, %{
        messages: [Message.user("queued")]
      })

    switch = dummy_switch({:resume, "AAAAAAAAAAAA", nil}, dropped: [dropped])
    state = info({:helyx_end, state.session_ref, :crashed}, %{state | switch: switch})
    assert state.switch.down == {:down, :crashed}

    state = Switch.done(state, {:error, :not_found})
    assert %Switch{target: :new, down: {:down, :crashed}, dropped: []} = state.switch
    assert {:infos, ["could not switch: " <> _]} = List.last(ViewModel.cells(state.vm))

    state = finish(state)
    assert state.session.id != current.id
    assert value(state) == "queued\ndraft"
    assert ViewModel.cells(state.vm) == [{:infos, ["new session"]}]

    failed = %{state | switch: dummy_switch(:new, down: {:down, :crashed})}
    assert catch_exit(Switch.done(failed, {:error, :invalid_cwd})) == {:session_down, :crashed}
  end

  test "/resume lists the other sessions, and Enter resumes the selected one",
       %{core: core, dir: dir, opts: opts} do
    first = saved(core, opts, "first prompt")
    second = saved(core, opts, "second prompt")
    {:ok, current} = start(core, opts)
    current_pid = Session.pid(current)
    state = current |> mount!(opts) |> command("/resume") |> listed()

    {:ok, saved_items, _} = Store.list_saved(Helyx.Core.store(core), dir, 256)

    expected =
      for s <- saved_items, s.id != current.id, do: {s.id, s.cwd, SessionList.line(s, false)}

    assert Enum.sort(Enum.map(expected, &elem(&1, 0))) == Enum.sort([first.id, second.id])
    assert state.list.items == expected
    assert value(state) == ""

    [_transcript, {%Rows{items: items, selected: 0}, rect}, _footer] =
      TUI.render(state, %{width: 160, height: 20})

    assert items == Enum.map(expected, &elem(&1, 2))
    assert rect.height == 4

    assert key(state, "up").list.selected == 0
    state = key(state, "down", "repeat")
    assert state.list.selected == 1
    assert key(state, "down").list.selected == 1

    {target, _cwd, _line} = Enum.at(expected, 1)
    state = key(state, "enter")
    assert state.list == nil
    state = finish(state)

    assert Process.alive?(current_pid)
    assert state.session.id == target
    cells = ViewModel.cells(state.vm)
    assert List.last(cells) == {:infos, ["resumed session"]}

    # Resuming a folder-backed session from a cwd-less TUI updates cwd, footer, and `/new`.
    {:ok, nocwd} = Helyx.Sessions.start(core, model: opts[:model])
    nocwd_state = nocwd |> mount!(Keyword.put(opts, :cwd, nil)) |> command("/resume") |> listed()
    assert nocwd_state.cwd == nil and nocwd_state.location == ""
    nocwd_state = nocwd_state |> key("enter") |> finish()
    assert nocwd_state.cwd == dir and nocwd_state.location != ""
    after_new = nocwd_state |> command("/new") |> finish()
    assert after_new.cwd == dir
    assert Enum.find(Helyx.Sessions.list_live(core), &(&1.id == after_new.session.id)).cwd == dir
    prompt = if target == first.id, do: "first prompt", else: "second prompt"
    assert match?(%Message{role: :user}, hd(cells)) and Message.text(hd(cells)) == prompt
  end

  test "Escape cancels a running /resume scan and closes an empty list",
       %{core: core, opts: opts} do
    {:ok, current} = start(core, opts)
    state = current |> mount!(opts) |> command("/resume")
    link = state.session
    assert %SessionList{items: nil, task: %Task{pid: pid, ref: ref}} = state.list

    [_transcript, {%Paragraph{text: "reading the sessions of this folder"}, _}, _footer] =
      TUI.render(state, %{width: 80, height: 20})

    for code <- ["up", "down", "enter", "x"], do: assert(key(state, code) == state)
    state = key(state, "esc")
    assert state.list == nil
    refute Process.alive?(pid)
    refute_received {^ref, _items}

    state = state |> command("/resume") |> listed()
    assert state.list.items == []

    [_transcript, {%Paragraph{text: "no other session in this folder"}, _}, _footer] =
      TUI.render(state, %{width: 80, height: 20})

    assert key(state, "x").list == state.list
    assert key(state, "o", "press", ["ctrl"]) == state
    assert type(state, "x") == state

    state = key(state, "esc")
    assert state.list == nil
    assert state.switch == nil
    assert state.session == link
  end

  test "a failed resume shows the error and stays on the current session",
       %{core: core, opts: opts} do
    broken = saved(core, opts, "still open")

    :ok =
      Store.execute(
        Helyx.Core.store(core),
        "UPDATE sessions SET model = 'gone/echo' WHERE id = ?1",
        [broken.id]
      )

    {:ok, current} = start(core, opts)
    state = current |> mount!(opts) |> command("/resume") |> listed()
    link = state.session
    assert [{id, _cwd, _line}] = state.list.items
    assert id == broken.id

    state = state |> key("enter") |> finish()
    assert state.session == link
    assert Process.alive?(Session.pid(current))

    assert List.last(ViewModel.cells(state.vm)) ==
             {:infos, ["could not switch: the model has an unknown provider"]}

    assert command(state, "hi").vm.reason == nil
  end

  test "terminate ends a switch that runs", %{core: core, opts: opts} do
    {:ok, idle} = start(core, opts)
    state = idle |> mount!(opts) |> command("/new")
    pid = state.switch.task.pid
    ref = Process.monitor(pid)
    assert TUI.terminate(:normal, state) == :ok
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  test "a crash of the switch Task is a failed switch, and Enter works again",
       %{core: core, opts: opts} do
    {:ok, current} = start(core, opts)
    state = mount!(current, opts)
    session = %{state.session | conn: hold_start()}
    state = %{state | session: session}

    Process.flag(:trap_exit, true)
    %{switch: %{task: %Task{pid: pid, ref: ref}}} = state = command(state, "/new")
    assert_receive :start_held
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed} = down
    state = info(down, state)

    assert state.switch == nil
    assert state.session == session
    assert {:infos, ["could not switch: " <> _]} = List.last(ViewModel.cells(state.vm))
    assert command(state, "hi").vm.reason == nil
  end

  defmodule RaiseOnStart do
    @moduledoc false
    @behaviour Helyx.Tool
    def flag, do: {__MODULE__, :raise}
    @impl true
    def name, do: "raises"
    @impl true
    def description, do: "Raises in check/0."
    @impl true
    def parameters, do: %{"type" => "object"}
    @impl true
    def check, do: if(:persistent_term.get(flag(), false), do: raise("boom"), else: :ok)
    @impl true
    def run(_args, _cwd), do: {:ok, ""}
  end

  test "a server crash at /new answers :failed, keeps the connection, and Enter works again",
       %{dir: dir, opts: opts} do
    core = :"switch_raise_#{System.unique_integer([:positive])}"
    sessions = Path.join(dir, "raise_sessions")

    start_supervised!(
      {Helyx.Core,
       name: core, plugins: [Fake, RaiseOnStart], sessions_dir: sessions, model: "fake/echo"},
      id: core
    )

    {:ok, current} = start(core, opts)
    state = mount!(current, opts)
    link = state.session
    :persistent_term.put(RaiseOnStart.flag(), true)
    on_exit(fn -> :persistent_term.erase(RaiseOnStart.flag()) end)

    %{switch: %{task: %Task{ref: ref}}} = state = command(state, "/new")
    assert_receive {^ref, {:error, :failed}} = answer
    state = info(answer, state)

    assert state.switch == nil
    assert state.session == link

    assert List.last(ViewModel.cells(state.vm)) ==
             {:infos, ["could not switch: the server failed"]}

    assert command(state, "hi").vm.reason == nil
  end

  test "a server with no sessions directory: /new saves nothing and /resume lists nothing",
       %{core: core, opts: opts} do
    _other = saved(core, opts, "saved")
    bare = :"switch_bare_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: bare, plugins: [Fake], model: "fake/echo"}, id: bare)
    {:ok, current} = start(bare, opts)

    state = current |> mount!(opts) |> command("/resume") |> listed()
    assert state.list.items == []
    state = state |> key("esc") |> command("/new") |> finish()

    assert ViewModel.cells(state.vm) == [
             {:notice, Helyx.Reason.text(:not_saved)},
             {:infos, ["new session"]}
           ]
  end

  test "the list keeps one item row, and the transcript one row from 4 rows of room" do
    list = %SessionList{items: for(n <- 1..5, do: {"id#{n}", "/r", "line #{n}"})}

    for {room, expected} <- [{3, 3}, {4, 3}, {5, 4}, {8, 7}, {9, 7}],
        do: assert(SessionList.rows(list, room) == expected)

    assert SessionList.rows(%SessionList{items: []}, 9) == 3
    assert SessionList.key(%SessionList{items: []}, "enter") == :close
  end
end
