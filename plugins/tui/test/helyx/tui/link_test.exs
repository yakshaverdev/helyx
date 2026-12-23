defmodule Helyx.TUI.LinkTest do
  # The TUI over the wire (docs/features/tui-attach.md, slice 3), driven
  # through the app callbacks on a real server.
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [wait_ms: 0, wait_until: 1]

  alias ExRatatui.Event.{Key, Paste}
  alias Helyx.Client.Wire
  alias Helyx.Client.Wire.Connection
  alias Helyx.{Event, Message}
  alias Helyx.Provider.Fake
  alias Helyx.Sessions.Summary
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.Frame
  alias Helyx.TUI
  alias Helyx.TUI.{Composer, Link, SessionList, Switch, ViewModel}

  @moduletag :tmp_dir
  @slow %Message.ToolCall{id: "c", name: "slow", arguments: %{"ms" => 60_000, "text" => "x"}}

  setup %{tmp_dir: dir} do
    core = :"link_core_#{System.unique_integer([:positive])}"
    plugins = [Fake, Helyx.TUI.Test.Tool.Slow, Helyx.Tool.Question]

    start_supervised!(
      {Helyx.Core,
       name: core, plugins: plugins, sessions_dir: Path.join(dir, "sessions"), model: "fake/echo"}
    )

    transport = start_supervised!({WebSocket, core: core, port: 0})
    %{core: core, port: WebSocket.port(transport), cwd: dir}
  end

  defp dial(port), do: Wire.connect({127, 0, 0, 1}, port, fn -> "token" end, wait_ms())

  defp connect(port) do
    {:ok, socket, ws} = dial(port)
    {:ok, conn, ref} = Connection.open(socket, ws)
    {conn, ref}
  end

  defp open_session(c, opts \\ []) do
    {conn, ref} = connect(c.port)
    {:ok, id} = Connection.start(conn, [cwd: c.cwd] ++ Keyword.take(opts, [:model]))
    {conn, ref, id}
  end

  defp started(c, opts \\ []) do
    {conn, _ref, id} = open_session(c, opts)
    mount_opts = if opts[:reconnect], do: [reconnect: fn -> dial(c.port) end], else: []
    mount!(%Link{conn: conn, id: id}, c.cwd, mount_opts)
  end

  # Stub terminal_size_fn (#730) and drain the mount git-branch task before events.
  defp mount!(session, cwd, opts \\ []) do
    opts = [session: session, cwd: cwd, terminal_size_fn: fn -> {:error, :no_tty} end] ++ opts
    {:ok, state} = TUI.mount(opts)
    branch_reply(state)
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

  defp lose(state) do
    conn = state.session.conn
    Process.exit(server_of(:sys.get_state(conn).socket), :kill)
    assert_receive {:DOWN, _ref, :process, ^conn, {:shutdown, {:closed, _code}}} = down
    down
  end

  defp texts(state, role),
    do: for(%Message{role: ^role} = m <- ViewModel.cells(state.vm), do: Message.text(m))

  defp value(state), do: ExRatatui.textarea_get_value(state.composer.input)

  defp branch_reply(%{branch_ref: ref} = state) do
    assert_receive {^ref, _branch} = reply
    info(reply, state)
  end

  defp info(msg, state) do
    {:noreply, state} = TUI.handle_info(msg, state)
    state
  end

  defp key(state, code, mods \\ []) do
    {:noreply, state} = TUI.handle_event(%Key{code: code, kind: "press", modifiers: mods}, state)
    state
  end

  defp command(state, text) do
    {:noreply, state} = TUI.handle_event(%Paste{content: text}, state)
    key(state, "enter")
  end

  defp until(state, match?) do
    assert_receive {:helyx_event, sub, %Event{} = event}
    state = info({:helyx_event, sub, event}, state)
    state = if event.type == :turn_end, do: branch_reply(state), else: state
    if match?.(event), do: state, else: until(state, match?)
  end

  defp tool_running?(event),
    do: match?(%Event{type: :message_end, data: %{message: %{role: :assistant}}}, event)

  defp finish(%{switch: nil} = state), do: state

  defp finish(%{switch: %Switch{task: %Task{ref: task}}} = state) do
    receive do
      {:helyx_event, _, _} = msg -> finish(info(msg, state))
      {:helyx_end, _, _} = msg -> finish(info(msg, state))
      {^task, _} = msg -> finish(info(msg, state))
    after
      wait_ms() -> flunk("the switch did not end")
    end
  end

  defp listed(%{list: %SessionList{task: %Task{ref: ref}}} = state) do
    assert_receive {^ref, _items} = answer
    info(answer, state)
  end

  defp turn_ends(0), do: :ok

  defp turn_ends(n) do
    assert_receive {:helyx_event, _sub, %Event{type: type}}, wait_ms()
    turn_ends(if type == :turn_end, do: n - 1, else: n)
  end

  defp stub(answer) do
    test = self()
    spawn_link(fn -> stub_loop(test, answer) end)
  end

  defp stub_loop(test, answer) do
    receive do
      {:"$gen_call", from, {:request, op, _}} ->
        send(test, {:stub, op})
        GenServer.reply(from, answer.(op))

      {:"$gen_call", from, {:unsubscribe, _}} ->
        send(test, {:stub, "unsubscribe"})
        GenServer.reply(from, answer.("unsubscribe"))
    end

    stub_loop(test, answer)
  end

  test "the quit aborts nothing: the turn runs on, and a TUI that resumes the folder joins it",
       c do
    :ok = Fake.script(c.core, "slow", [[@slow], ["done"]])
    {conn, ref, id} = open_session(c, model: "fake/slow")

    tui =
      Task.async(fn ->
        state =
          mount!(%Link{conn: conn, id: id}, c.cwd) |> command("go") |> until(&tool_running?/1)

        TUI.terminate(:normal, state)
      end)

    assert Task.await(tui, :infinity) == :ok
    assert_receive {:DOWN, ^ref, :process, ^conn, :normal}
    assert [%{id: ^id, status: :running}] = Helyx.Sessions.list_live(c.core)

    {conn, _ref} = connect(c.port)
    assert {:ok, ^id} = Connection.resume(conn, cwd: c.cwd)
    state = mount!(%Link{conn: conn, id: id}, c.cwd)
    assert state.busy
    assert Enum.any?(ViewModel.cells(state.vm), &match?({:tool, %{id: "c"}, _, nil}, &1))
  end

  test "a new session gets the default model of the server; Alt+Enter sends a follow-up", c do
    state = started(c)
    assert state.vm.model == "fake/echo"

    {:noreply, state} = TUI.handle_event(%Paste{content: "later"}, state)
    state = state |> key("enter", ["alt"]) |> until(&(&1.type == :turn_end))
    assert Enum.any?(ViewModel.cells(state.vm), &match?(%Message{role: :user}, &1))
    assert Link.answer(state.session, "no-ask", %{"answers" => []}) == {:error, :not_waiting}
  end

  test "refused abort, detach, and switch errors map to fixed text", c do
    state = started(c)
    id = state.session.id

    answers = fn
      "abort" -> {:error, :timeout}
      "start" -> {:ok, "AAAAAAAAAAAA"}
      "unsubscribe" -> {:error, :busy}
    end

    state = %{state | session: %Link{conn: stub(answers), id: id}}

    state = key(state, "esc")
    assert_receive {Link, :abort, "no answer from the server"} = msg
    state = info(msg, state)
    assert state.vm.reason == "no answer from the server"

    state = state |> command("/new") |> finish()
    assert state.session.id == id

    assert List.last(ViewModel.cells(state.vm)) ==
             {:infos, ["could not switch: too many requests wait"]}

    reasons = [
      {:too_many_sessions, "too many sessions on the server"},
      {{:start_failed, ~s(:open_timeout)}, "the server could not open the session"},
      {{:unknown_provider, "nope"}, "the model has an unknown provider"},
      {{:invalid_model_ref, "bad"}, "the model ref is not valid"},
      {:failed, "the server failed"},
      {:bad_params, "the session did not open"}
    ]

    Enum.reduce(reasons, {state, ["could not switch: too many requests wait"]}, fn {reason, text},
                                                                                   {state, seen} ->
      session = %Link{conn: stub(fn "start" -> {:error, reason} end), id: id}
      state = %{state | session: session} |> command("/new") |> finish()
      expected = seen ++ ["could not switch: " <> text]
      assert List.last(ViewModel.cells(state.vm)) == {:infos, expected}
      {state, expected}
    end)
  end

  test "wire size bounds: 4 MiB accepted, >4 MiB and >25 MiB rejected without sending", c do
    state = started(c)
    session = %Link{conn: stub(fn _op -> :ok end), id: state.session.id}
    state = %{state | session: session}
    at = String.duplicate("a", Helyx.Session.max_text_bytes())
    big = at <> "a"

    oversized = %{state | vm: %{state.vm | model: big}} |> command("/new") |> finish()

    assert List.last(ViewModel.cells(oversized.vm)) ==
             {:infos, ["could not switch: the model is over 4 MiB"]}

    refute_received {:stub, _op}

    state = command(state, at)
    assert state.vm.reason == nil
    assert_receive {:stub, "steer"}
    assert Link.compact(session, at) == :ok
    assert_receive {:stub, "compact"}
    assert Link.set_model(session, at) == :ok
    assert_receive {:stub, "set_model"}

    assert command(state, big).vm.reason == "not sent: over 4 MiB"
    assert Link.compact(session, big) == {:error, :text_too_large}
    assert Link.set_model(session, big) == {:error, {:invalid_model_ref, big}}
    for op <- ["steer", "compact", "set_model"], do: refute_received({:stub, ^op})

    over_wire = %Link{conn: self(), id: String.duplicate("s", Frame.max_request())}

    for follow_up? <- [false, true] do
      assert Link.send_text(over_wire, "hello", follow_up?) ==
               {:reject, "not sent: over 25 MiB of wire text"}
    end
  end

  test "a plain text at the bound, then a follow-up: the connection stays open", c do
    {conn, ref, id} = open_session(c)
    {:ok, _snapshot, _sub} = Connection.subscribe(conn, id)
    session = %Link{conn: conn, id: id}
    text = String.duplicate("a", Helyx.Session.max_text_bytes())

    assert Link.send_text(session, text, false) == :ok
    assert Link.send_text(session, text, true) == :ok
    turn_ends(2)
    refute_received {:DOWN, ^ref, :process, ^conn, _reason}
  end

  # Worst JSON escaping (~6x) at 4 MiB overflows the server's 64 MiB outbound
  # queue when the client stalls, closing with 4408.
  @tag :slow
  test "the worst JSON form at the bound and a slow client: the server closes it with 4408", c do
    {:ok, socket, ws} = dial(c.port)
    server = server_of(socket)
    {:ok, conn, ref} = Connection.open(socket, ws)
    {:ok, id} = Connection.start(conn, cwd: c.cwd)
    {:ok, _snapshot, _sub} = Connection.subscribe(conn, id)
    text = String.duplicate("\u0001", Helyx.Session.max_text_bytes())
    assert Link.send_text(%Link{conn: conn, id: id}, text, false) == :ok

    :erlang.suspend_process(conn)
    wait_until(fn -> {:close, 4408} in elem(Process.info(server, :messages), 1) end)
    :erlang.resume_process(conn)
    assert_receive {:DOWN, ^ref, :process, ^conn, {:shutdown, {:closed, code}}}
    assert code in [4408, nil]
  end

  test "SessionList.line sanitizes server ids and caps timestamps past year 9999" do
    base = %Summary{id: "a", cwd: "/w", model: "m", mtime: 0, prompt: "p"}
    assert SessionList.line(%{base | id: "a\e[2J\nb"}, false) =~ ~r/\Aa\?\[2J b  /

    for mtime <- [253_402_300_800, 2 ** 64, 10 ** 1_023],
        do: assert(SessionList.line(%{base | mtime: mtime}, false) == "a  >9999-12-31  m  p")

    assert SessionList.line(%{base | mtime: 253_402_300_799}, false) =~ ~r/\Aa  \d{4,5}-/
  end

  test "Escape aborts the turn and /model sets the model over the wire", c do
    :ok = Fake.script(c.core, "slow", [[@slow], ["done"]])

    state =
      c
      |> started(model: "fake/slow")
      |> command("go")
      |> until(&tool_running?/1)
      |> key("esc")
      |> until(&match?(%Event{type: :turn_end, data: %{outcome: :aborted}}, &1))
      |> command("/model fake/echo")
      |> until(&(&1.type == :model_change))

    assert state.vm.model == "fake/echo"
  end

  test "/new detaches live session, /resume lists >50 items, and Enter resumes it live", c do
    state = c |> started() |> command("first") |> until(&(&1.type == :turn_end))
    first = state.session.id

    state = state |> command("/new") |> finish()
    assert %Link{id: second} = state.session
    live = Enum.map(Helyx.Sessions.list_live(c.core), & &1.id)
    assert Enum.sort(live) == Enum.sort([first, second])

    for _ <- 1..50 do
      id = Helyx.Session.Id.new()
      {:ok, h} = Helyx.Test.SessionFile.create(c.core, id, c.cwd, "fake/echo", nil, now: 1_000)
      Helyx.Test.SessionFile.append_message(h, Message.user("older"), now: 1_000)
    end

    state = state |> command("/resume") |> listed()
    assert length(state.list.items) == 51
    assert {^first, _cwd, _line} = hd(state.list.items)
    state = state |> key("enter") |> finish()
    assert state.session.id == first
    cells = ViewModel.cells(state.vm)
    assert Message.text(hd(cells)) == "first"
    assert List.last(cells) == {:infos, ["resumed session"]}
  end

  test "a request that the wire refuses stays in the composer, and the TUI says why", c do
    closed = "no connection to the server"
    state = started(c)
    conn = state.session.conn
    Process.exit(conn, :kill)
    assert_receive {:DOWN, _ref, :process, ^conn, :killed}

    state = command(state, "hello")
    assert state.vm.reason == closed
    assert value(state) == "hello"

    state = %{state | composer: Composer.clear(state.composer)}
    state = command(state, "/model fake/other")
    assert List.last(ViewModel.cells(state.vm)) == {:notice, closed}
    assert value(state) == "/model fake/other"

    state = %{state | composer: Composer.clear(state.composer)} |> command("/resume") |> listed()
    assert state.list.items == []
    assert state.list.empty == "could not list the sessions: " <> closed
  end

  # docs/features/tui-attach.md, decision 11.
  test "a lost connection reconnects: replay gives missed events once, snapshot replaces state",
       c do
    state = started(c, reconnect: true)
    %{id: id, conn: conn} = state.session
    state = state |> command("one") |> until(&(&1.type == :turn_end))
    instance = state.vm.instance_id

    # Missed turn arrives via replay.
    down = lose(state)

    Task.await(
      Task.async(fn ->
        {other, _} = connect(c.port)
        {:ok, _, _} = Connection.subscribe(other, id)
        :ok = Connection.steer(other, id, "two")
        turn_ends(1)
      end)
    )

    state = branch_reply(info(down, state))
    refute state.session.conn == conn
    assert state.vm.instance_id == instance
    assert texts(state, :user) == ["one", "two"]
    assert texts(state, :assistant) == ["one", "two"]
    assert List.last(ViewModel.cells(state.vm)) == {:infos, ["reconnected"]}

    # Live events continue; events at or below seq are ignored.
    state = state |> command("three") |> until(&(&1.type == :turn_end))
    assert texts(state, :user) == ["one", "two", "three"]

    for {type, data} <- [
          queue_dropped: %{messages: [Message.user("again")]},
          turn_end: %{outcome: :done}
        ] do
      again = %Event{
        type: type,
        session_id: id,
        instance_id: instance,
        turn_id: nil,
        seq: state.vm.seq,
        data: data
      }

      assert info({:helyx_event, state.session_ref, again}, state).vm == state.vm
    end

    # Resume creates a new instance: reconnect receives a snapshot.
    down = lose(state)
    :ok = Helyx.Sessions.stop(%Helyx.Session{id: id, core: c.core})
    {other, _ref} = connect(c.port)
    {:ok, ^id} = Connection.resume(other, id: id)
    state = branch_reply(info(down, state))
    refute state.vm.instance_id == instance
    assert texts(state, :user) == ["one", "two", "three"]
    assert List.last(ViewModel.cells(state.vm)) == {:infos, ["reconnected"]}

    # Failed reconnect or stopped session exits the TUI.
    down = lose(state)
    failed = %{state | reconnect: fn -> {:error, "no server runs for /d"} end}

    assert catch_exit(info(down, failed)) ==
             {:connection_down, {:reconnect, "no server runs for /d"}}

    assert Link.down_text({:reconnect, "no server runs for /d"}) ==
             "lost the connection to the server: no server runs for /d"

    :ok = Helyx.Sessions.stop(%Helyx.Session{id: id, core: c.core})
    assert catch_exit(info(down, state)) == {:session_down, :session_not_found}
  end

  test "a snapshot reconnect keeps the picker of the same ask; another ask gets a fresh one", c do
    opts = [%{"label" => "a", "description" => "A"}, %{"label" => "b", "description" => "B"}]
    q = &%{"question" => &1, "header" => "Pick", "multi_select" => false, "options" => opts}
    args = %{"questions" => [q.("One?"), q.("Two?")]}
    call = %Message.ToolCall{id: "q1", name: "question", arguments: args}

    :ok = Fake.script(c.core, "ask", [[call], ["Done."]])

    state =
      c
      |> started(model: "fake/ask", reconnect: true)
      |> command("go")
      |> until(&match?(%Event{type: :ask}, &1))

    state = state |> key("down") |> key("enter")
    state = Enum.reduce(~w(x y), state, &key(&2, &1))
    picker = state.question
    assert %{at: 1, answers: [_], other: "xy"} = picker

    # A seq past the server's last event forces a snapshot reply on reconnect.
    down = lose(state)
    state = branch_reply(info(down, put_in(state.vm.seq, state.vm.seq + 1_000)))
    assert List.last(ViewModel.cells(state.vm)) == {:infos, ["reconnected"]}
    assert state.question == picker

    down = lose(state)
    other = put_in(state.question.ask_id, "another")
    state = branch_reply(info(down, put_in(other.vm.seq, other.vm.seq + 1_000)))
    assert %{ask_id: ask, at: 0, answers: [], other: ""} = state.question
    assert ask == picker.ask_id
  end

  test "session end, connection end, and refused mount subscribe exit the TUI", c do
    state = started(c)
    :ok = Helyx.Sessions.stop(%Helyx.Session{id: state.session.id, core: c.core})
    sub = state.session_ref
    assert_receive {:helyx_end, ^sub, :stopped} = msg
    assert catch_exit(info(msg, state)) == {:session_down, :stopped}

    state = started(c)
    conn = state.session.conn
    Process.exit(conn, :kill)
    assert_receive {:DOWN, _ref, :process, ^conn, :killed} = down
    assert catch_exit(info(down, state)) == {:connection_down, :killed}

    {conn, ref, id} = open_session(c)
    Process.exit(conn, :kill)
    assert_receive {:DOWN, ^ref, :process, ^conn, :killed}

    opts = [
      session: %Link{conn: conn, id: id},
      cwd: c.cwd,
      terminal_size_fn: fn -> {:error, :no_tty} end
    ]

    assert catch_exit(TUI.mount(opts)) == {:connection_down, :closed}

    for {reason, text} <- [
          {{:shutdown, :broken}, "the server broke the wire contract"},
          {{:shutdown, {:closed, 4408}}, "the server closed a slow connection"},
          {{:shutdown, {:closed, nil}}, "the server closed the connection"},
          {:timeout, "could not subscribe to the session: no answer from the server"},
          {:killed, "the connection to the server ended"}
        ],
        do: assert(Link.down_text(reason) == text)
  end
end
