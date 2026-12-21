defmodule Helyx.Tool.AgentTest do
  # The agent tool: a child session per call, its result, its link to the
  # parent, its depth, and the four ends of a child: an abort of the parent
  # turn, a stop of the parent session, a Core stop, and a child that ends
  # by itself (docs/features/agent-tool.md).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]
  import Helyx.Test.Events, only: [collect_until: 1]

  alias Helyx.{Message, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Store

  @moduletag :tmp_dir

  defmodule Report do
    @moduledoc false
    # The scripts of `Fake`; a provider option `report: pid` sends each
    # `init/3` options to `pid` with the session id.
    @behaviour Helyx.Provider
    @behaviour Helyx.Provider.Loop

    @impl true
    def id, do: "report"

    @impl Helyx.Provider
    def init(model, _tools, opts) do
      if pid = opts[:report], do: send(pid, {:init, opts[:session_id], opts})
      {:ok, Helyx.Provider.Loop.new(__MODULE__, model, opts)}
    end

    @impl Helyx.Provider
    defdelegate request(request, from, state), to: Helyx.Provider.Loop

    @impl Helyx.Provider
    defdelegate info(message, state), to: Helyx.Provider.Loop

    @impl Helyx.Provider.Loop
    defdelegate stream(model, context, opts), to: Fake
  end

  defmodule Kept do
    @moduledoc false
    # Holds `:kept`, which its release keeps, then blocks as the block tool
    # does: the stop of a child that runs it leaves a handle held.
    @behaviour Helyx.Tool

    @impl true
    def name, do: "kept"
    @impl true
    def description, do: "Holds a handle that its release keeps."
    @impl true
    def parameters, do: %{"type" => "object"}

    @dialyzer {:nowarn_function, run: 2}
    @impl true
    def run(args, cwd) do
      :ok = Helyx.Tool.hold(:kept)
      Helyx.Test.Tool.Block.run(args, cwd)
    end

    @impl true
    def release(handles, _mode, _deadline), do: handles
  end

  defmodule Marked do
    @moduledoc false
    # Two ModelContext plugins that send each build, with the session id,
    # to the process registered as `<core>_builds`, if one is.
    defmacro __using__(_opts) do
      quote do
        @behaviour Helyx.ModelContext

        @impl true
        def build(context, opts) do
          if pid = Process.whereis(:"#{opts[:core]}_builds"),
            do: send(pid, {:built, opts[:session_id], __MODULE__})

          context
        end
      end
    end
  end

  defmodule First do
    @moduledoc false
    use Marked
  end

  defmodule Second do
    @moduledoc false
    use Marked
  end

  defmodule Commands do
    @moduledoc false
    # A ModelContext plugin that sends the session id of each user text that
    # it gets to the process registered as `<core>_builds`.
    @behaviour Helyx.ModelContext

    @impl true
    def build(context, _opts), do: context

    @impl true
    def user_text(text, opts) do
      send(Process.whereis(:"#{opts[:core]}_builds"), {:user_text, opts[:session_id]})
      text
    end
  end

  defmodule HangingChild do
    @moduledoc false
    @behaviour Helyx.Provider
    @behaviour Helyx.Provider.Loop

    @impl Helyx.Provider
    def id, do: "hang_child"

    @impl Helyx.Provider
    def init(model, _tools, opts) do
      {:ok, %{Helyx.Provider.Loop.new(__MODULE__, model, opts) | opts: opts}}
    end

    @impl Helyx.Provider
    defdelegate request(request, from, state), to: Helyx.Provider.Loop

    @impl Helyx.Provider
    defdelegate info(message, state), to: Helyx.Provider.Loop

    @impl Helyx.Provider.Loop
    def stream(_model, %Helyx.Context{messages: messages}, opts),
      do: stream_for(List.last(messages), opts)

    defp stream_for(%Message{role: :tool_result}, _opts),
      do: {:ok, [{:text_delta, "Done."}, {:done, %{stop_reason: :end_turn, usage: nil}}]}

    defp stream_for(%Message{role: :user} = m, opts) do
      case Message.text(m) do
        "hang" ->
          notify = Keyword.fetch!(opts, :notify)
          {:ok, hang_stream(notify)}

        _other ->
          call = %ToolCall{
            id: "c1",
            name: "agent",
            arguments: %{"description" => "hang", "prompt" => "hang"}
          }

          {:ok, [{:tool_call, call}, {:done, %{stop_reason: :tool_use, usage: nil}}]}
      end
    end

    defp hang_stream(notify) do
      Stream.resource(
        fn ->
          send(notify, {:child_stream, self()})
          :open
        end,
        fn :open -> receive do: (:never -> {[], :open}) end,
        fn _ -> :ok end
      )
    end
  end

  setup %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: core,
       plugins: [
         Fake,
         Report,
         Helyx.Tool.Agent,
         Helyx.Tool.Question,
         Helyx.Tool.ToolSearch,
         Helyx.Tool.Read,
         Helyx.Test.Tool.Block,
         Kept
       ],
       sessions_dir: dir},
      id: core
    )

    %{core: core}
  end

  defp agent(id, prompt \\ "the task"),
    do: %ToolCall{
      id: id,
      name: "agent",
      arguments: %{"description" => "a task", "prompt" => prompt}
    }

  # The parent and its children share the model of the parent: its script
  # gives one response per call, in the order the calls come.
  defp parent(core, dir, responses, opts \\ []) do
    model = "agent_#{System.unique_integer([:positive])}"
    :ok = Fake.script(core, model, responses)
    {provider, opts} = Keyword.pop(opts, :provider, "fake")
    {:ok, session} = Helyx.Sessions.start(core, [model: "#{provider}/#{model}", cwd: dir] ++ opts)
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    session
  end

  # A response that blocks the child in the block tool; the test gets
  # `{:blocked, child_id}`.
  defp block,
    do: [%ToolCall{id: "b1", name: "block", arguments: %{"to" => Helyx.Test.Gate.open()}}]

  defp results(events),
    do: for(%{message: m} <- Helyx.Test.Events.of_type(events, :tool_execution_end), do: m)

  defp messages(events), do: Helyx.Test.Events.messages(events)

  defp child_id(session, call_id), do: Helyx.Sessions.child_id(session.id, call_id)

  defp child_pid(core, id), do: Session.pid(%Session{id: id, core: core})

  test "the result is the child's final text, and the child is linked and stopped", %{
    core: core,
    tmp_dir: dir
  } do
    session = parent(core, dir, [[agent("c1")], ["child ", "answer"], ["Done."]])
    events = collect_until(:turn_end)

    assert [result] = results(events)
    refute result.is_error
    id = child_id(session, "c1")
    assert Message.text(result) == "child answer"
    assert child_pid(core, id) == nil

    store = Helyx.Core.store(core)
    assert {:ok, meta} = Store.find(store, id)
    assert meta.parent == %{session_id: session.id, call_id: "c1"}

    assert meta.model ==
             :sys.get_state(Session.pid(session)).model |> Helyx.ModelRef.to_string()

    assert meta.cwd == dir
    assert {:ok, [summary], nil} = Store.list_saved(store, :all, 50)
    assert summary.id == session.id
  end

  test "a child has no agent tool, so it cannot start a child", %{core: core, tmp_dir: dir} do
    session = parent(core, dir, [[agent("c1")], [agent("c2")], ["no agent"], ["Done."]])
    [result] = results(collect_until(:turn_end))
    assert Message.text(result) == "no agent"

    {:ok, jsonl} = Store.export_jsonl(Helyx.Core.store(core), child_id(session, "c1"))
    assert jsonl =~ "unknown tool: agent"
  end

  test "a child has no question tool: no user watches it", %{core: core, tmp_dir: dir} do
    question = %ToolCall{id: "q1", name: "question", arguments: %{"questions" => []}}
    session = parent(core, dir, [[agent("c1")], [question], ["no question"], ["Done."]])
    [result] = results(collect_until(:turn_end))
    assert Message.text(result) == "no question"

    {:ok, jsonl} = Store.export_jsonl(Helyx.Core.store(core), child_id(session, "c1"))
    assert jsonl =~ "unknown tool: question"
  end

  test "a child has no tool_search: it opens no tool source", %{core: core, tmp_dir: dir} do
    search = %ToolCall{id: "s1", name: "tool_search", arguments: %{"query" => "x"}}
    session = parent(core, dir, [[agent("c1")], [search], ["no search"], ["Done."]])
    [result] = results(collect_until(:turn_end))
    assert Message.text(result) == "no search"

    {:ok, jsonl} = Store.export_jsonl(Helyx.Core.store(core), child_id(session, "c1"))
    assert jsonl =~ "unknown tool: tool_search"
  end

  # #797: the `init/3` of a child gets the provider options of the parent
  # process, those of its start, then those of its resume.
  test "a child starts with the provider options of its parent", %{core: core, tmp_dir: dir} do
    provider_opts = [persist: false, report: self()]
    script = [[agent("c1")], ["child"], ["Done."], [agent("c2")], ["again"], ["Done."]]
    session = parent(core, dir, script, provider: "report", provider_opts: provider_opts)

    [result] = results(collect_until(:turn_end))
    assert Message.text(result) == "child"
    child = child_id(session, "c1")
    assert_receive {:init, ^child, opts}
    assert Keyword.take(opts, [:persist, :report]) == provider_opts

    :ok = Helyx.Sessions.stop(session)

    {:ok, resumed, _} =
      Helyx.Sessions.resume(core, id: session.id, provider_opts: [report: self()])

    {:ok, _snapshot, _ref} = Session.subscribe(resumed)
    :ok = Session.prompt(resumed, "more")

    [result] = results(collect_until(:turn_end))
    assert Message.text(result) == "again"
    child = child_id(session, "c2")
    assert_receive {:init, ^child, opts}
    assert Keyword.take(opts, [:persist, :report]) == [report: self()]
  end

  # #854: the child gets the ModelContext of its parent, not the first one.
  test "a child gets the ModelContext of its parent", %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    d = Path.join(dir, "context")
    plugins = [Fake, Helyx.Tool.Agent, First, Second]
    start_supervised!({Helyx.Core, name: core, plugins: plugins, sessions_dir: d}, id: core)
    Process.register(self(), :"#{core}_builds")

    session =
      parent(core, d, [[agent("c1")], ["child"], ["Done."]], model_context: Second)

    [result] = results(collect_until(:turn_end))
    assert Message.text(result) == "child"
    parent_id = session.id
    child = child_id(session, "c1")
    assert_receive {:built, ^parent_id, Second}
    assert_receive {:built, ^child, Second}
    refute_received {:built, _id, First}
  end

  test "the task of a child is not a text of a user, so no user command is expanded", %{
    tmp_dir: dir
  } do
    core = :"core_#{System.unique_integer([:positive])}"
    # A folder of its own: the Core of the setup holds the lock of `dir`.
    d = Path.join(dir, "command")
    plugins = [Fake, Helyx.Tool.Agent, Commands]
    start_supervised!({Helyx.Core, name: core, plugins: plugins, sessions_dir: d}, id: core)
    Process.register(self(), :"#{core}_builds")

    session = parent(core, dir, [[agent("c1", "/skill do it")], ["child"], ["Done."]])

    [result] = results(collect_until(:turn_end))
    assert Message.text(result) == "child"
    parent_id = session.id
    assert_receive {:user_text, ^parent_id}
    refute_received {:user_text, _child}
  end

  test "a child gets no tool that the parent lacks", %{core: core, tmp_dir: dir} do
    read = %ToolCall{id: "r1", name: "read", arguments: %{"path" => "x"}}

    session =
      parent(core, dir, [[agent("c1")], [read], ["no read"], ["Done."]], tools: ["agent"])

    [result] = results(collect_until(:turn_end))
    assert Message.text(result) == "no read"

    {:ok, jsonl} = Store.export_jsonl(Helyx.Core.store(core), child_id(session, "c1"))
    assert jsonl =~ "unknown tool: read"
  end

  test "a second call with the call id of an earlier child gets an error result", %{
    core: core,
    tmp_dir: dir
  } do
    session = parent(core, dir, [[agent("c1")], ["first"], ["Done."], [agent("c1")], ["Done."]])
    [first] = results(collect_until(:turn_end))
    assert Message.text(first) == "first"

    :ok = Session.prompt(session, "again")
    [second] = results(collect_until(:turn_end))
    assert second.is_error
    assert Message.text(second) =~ "eexist"

    {:ok, jsonl} = Store.export_jsonl(Helyx.Core.store(core), child_id(session, "c1"))
    assert jsonl =~ "first"
  end

  test "a failed child turn gives an error result with the reason", %{core: core, tmp_dir: dir} do
    _session = parent(core, dir, [[agent("c1")]])
    [result] = results(collect_until(:turn_end))
    assert result.is_error
    assert Message.text(result) =~ ~r/\Athe turn failed: .*no_script/
  end

  test "calls run together, and an abort of the parent turn ends each child", %{
    core: core,
    tmp_dir: dir
  } do
    blocked = block()
    session = parent(core, dir, [[agent("c1"), agent("c2")], blocked, blocked])

    assert_receive {:blocked, one}
    assert_receive {:blocked, two}
    # The ids come from the calls, so the user finds an aborted child.
    assert Enum.sort([one, two]) == Enum.sort([child_id(session, "c1"), child_id(session, "c2")])
    pids = [child_pid(core, one), child_pid(core, two)]
    refs = Enum.map(pids, &Process.monitor/1)

    :ok = Session.abort(session)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason})

    results = results(collect_until(:turn_end))

    assert Enum.map(results, &{&1.is_error, Message.text(&1)}) == [
             {true, "aborted"},
             {true, "aborted"}
           ]

    for id <- [one, two],
        do: assert({:ok, %{parent: %{}}} = Store.find(Helyx.Core.store(core), id))
  end

  test "a stop of the parent session ends the child", %{core: core, tmp_dir: dir} do
    session = parent(core, dir, [[agent("c1")], block()])
    assert_receive {:blocked, id}
    pid = child_pid(core, id)
    ref = Process.monitor(pid)

    :ok = Helyx.Sessions.stop(session)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  # The child's stop leaves `:kept` held, so its owner's report is not
  # `:ok`, and the release keeps the child held in the parent (#752).
  test "a stop of the parent reports a child whose stop left a handle held", %{
    core: core,
    tmp_dir: dir
  } do
    kept = [%ToolCall{id: "k1", name: "kept", arguments: %{"to" => Helyx.Test.Gate.open()}}]
    session = parent(core, dir, [[agent("c1")], kept])
    assert_receive {:blocked, id}
    pid = child_pid(core, id)
    ref = Process.monitor(pid)

    {result, log} = with_log(fn -> Helyx.Sessions.stop(session) end)
    assert {:error, {:not_released, [{%Session{id: ^id}, _owner}]}} = result
    assert log =~ ":kept"
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  test "a Core stop ends the child", %{core: core, tmp_dir: dir} do
    _session = parent(core, dir, [[agent("c1")], block()])
    assert_receive {:blocked, id}
    pid = child_pid(core, id)
    ref = Process.monitor(pid)

    :ok = stop_supervised(core)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  test "a child that ends by itself gives an error result", %{core: core, tmp_dir: dir} do
    _session = parent(core, dir, [[agent("c1")], block(), ["Done."]])
    assert_receive {:blocked, id}

    Process.exit(child_pid(core, id), :kill)
    [result] = results(collect_until(:turn_end))
    assert result.is_error
    # A killed child has no stop report, so the child stays held (#752).
    assert Message.text(result) == "a resource of the call could not be released"
  end

  test "the cleanup of a call stops only its child, not a later instance of the id", %{
    core: core,
    tmp_dir: dir
  } do
    blocked = block()
    _session = parent(core, dir, [[agent("c1")], blocked, blocked, ["Done."]])
    assert_receive {:blocked, id}
    pid = child_pid(core, id)
    ref = Process.monitor(pid)

    # The owner holds its cleanup while the child ends and a resume starts
    # a new instance of the id with work of its own.
    [owner] =
      for task <- Task.Supervisor.children(Helyx.Core.task_supervisor(core)),
          {:dictionary, dict} <- [Process.info(task, :dictionary)],
          match?({Helyx.Subagent, _, _}, dict[:"$initial_call"]),
          do: task

    true = :erlang.suspend_process(owner)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    {:ok, replacement, _} = Helyx.Sessions.resume(core, id: id)
    :ok = Session.prompt(replacement, "more")
    assert_receive {:blocked, ^id}
    new_pid = Session.pid(replacement)

    true = :erlang.resume_process(owner)
    [result] = results(collect_until(:turn_end))
    # The killed child has no stop report, so it stays held (#752).
    assert Message.text(result) == "a resource of the call could not be released"
    # The parent's result comes after the cleanup of the owner, so a stop of
    # the new instance would have ended it by now.
    assert Process.alive?(new_pid)
    assert [%{status: :running}] = for(i <- Helyx.Sessions.list_live(core), i.id == id, do: i)
  end

  test "a parent that crashes takes no release, and the owner stops the child", %{
    core: core,
    tmp_dir: dir
  } do
    session = parent(core, dir, [[agent("c1")], block()])
    assert_receive {:blocked, id}
    pid = child_pid(core, id)
    ref = Process.monitor(pid)

    Process.exit(Session.pid(session), :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  test "a child that the Core cap refuses gives an error result, and the parent goes on", %{
    core: core,
    tmp_dir: dir
  } do
    for _ <- 1..63, do: {:ok, _} = Helyx.Sessions.start(core, model: "fake/echo", cwd: dir)
    _session = parent(core, dir, [[agent("c1")], ["Done."]])
    events = collect_until(:turn_end)

    assert [result] = results(events)
    assert result.is_error
    assert Message.text(result) =~ "do this task yourself"
    assert Message.text(List.last(messages(events))) == "Done."
  end

  test "a call id over 256 bytes gives an error result and starts no session", %{
    core: core,
    tmp_dir: dir
  } do
    session = parent(core, dir, [[agent(String.duplicate("a", 257))], ["Done."]])
    [result] = results(collect_until(:turn_end))

    assert result.is_error
    assert Message.text(result) == "agent: the session did not start: :invalid_parent"
    assert Helyx.Sessions.list_live(core) |> Enum.map(& &1.id) == [session.id]
  end

  test "bad arguments give an error result and start no session", %{core: core, tmp_dir: dir} do
    call = %ToolCall{id: "c1", name: "agent", arguments: %{"description" => "x", "prompt" => 1}}
    session = parent(core, dir, [[call], ["Done."]])
    [result] = results(collect_until(:turn_end))

    assert result.is_error
    assert Message.text(result) == "prompt must be a string"
    assert Helyx.Sessions.list_live(core) |> Enum.map(& &1.id) == [session.id]
  end

  test "an unattended parent invoking a hanging sub-agent ends on the child's turn inactivity deadline",
       %{tmp_dir: dir} do
    core = :"core_#{System.unique_integer([:positive])}"
    d = Path.join(dir, "inactivity")

    start_supervised!(
      {Helyx.Core,
       name: core,
       plugins: [HangingChild, Helyx.Tool.Agent],
       sessions_dir: d,
       turn_inactivity_ms: 120,
       idle_stop_ms: 80},
      id: core
    )

    {:ok, session} =
      Helyx.Sessions.start(core, model: "hang_child/m", cwd: dir, provider_opts: [notify: self()])

    parent_pid = Session.pid(session)
    parent_ref = Process.monitor(parent_pid)

    :ok = Session.prompt(session, "go")

    assert_receive {:child_stream, stream_pid}, Helyx.Test.Events.wait_ms()
    stream_ref = Process.monitor(stream_pid)

    assert_receive {:DOWN, ^stream_ref, :process, ^stream_pid, _reason},
                   Helyx.Test.Events.wait_ms()

    assert_receive {:DOWN, ^parent_ref, :process, ^parent_pid, {:shutdown, :idle}},
                   Helyx.Test.Events.wait_ms()

    assert {:ok, resumed, _origin} = Helyx.Sessions.resume(core, id: session.id)
    {:ok, snapshot, _ref} = Session.subscribe(resumed)
    assert snapshot.turn == nil

    tool_result = Enum.find(snapshot.messages, &(&1.role == :tool_result))
    assert tool_result.is_error
    assert Message.text(tool_result) =~ "the turn failed:"
    assert Message.text(List.last(snapshot.messages)) == "Done."
  end
end
