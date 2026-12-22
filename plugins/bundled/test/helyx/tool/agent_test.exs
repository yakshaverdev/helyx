defmodule Helyx.Tool.AgentTest do
  # The agent tool: child sessions, tool/context inheritance, errors, and the
  # ways a child ends (docs/features/agent-tool.md).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [with_log: 1]
  import Helyx.Test.Events, only: [collect_until: 1, messages: 1, snapshot: 1, wait_ms: 0]

  alias Helyx.Message
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Sessions
  alias Helyx.Store

  @moduletag :tmp_dir

  defmodule Report do
    @moduledoc false
    @behaviour Helyx.Provider
    @behaviour Helyx.Provider.Loop

    @impl true
    def id, do: "report"

    @impl true
    def native_tools?, do: false

    @impl Helyx.Provider
    def init(model, _tools, opts) do
      if pid = opts[:report], do: send(pid, {:init, opts[:session_id], opts})
      {:ok, %{Helyx.Provider.Loop.new(__MODULE__, model, opts) | opts: opts}}
    end

    @impl Helyx.Provider
    defdelegate request(request, from, state), to: Helyx.Provider.Loop
    @impl Helyx.Provider
    defdelegate info(message, state), to: Helyx.Provider.Loop

    @impl Helyx.Provider.Loop
    def stream(model, %Helyx.Context{messages: messages} = context, opts) do
      with notify when is_pid(notify) <- opts[:notify],
           %Message{role: :user} = message <- List.last(messages),
           "hang" <- Message.text(message) do
        {:ok, hang_stream(notify)}
      else
        _ -> Fake.stream(model, context, opts)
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

  defmodule Kept do
    @moduledoc false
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

  defmodule First do
    @moduledoc false
    @behaviour Helyx.ModelContext

    @impl true
    def build(ctx, opts),
      do: Helyx.Tool.AgentTest.send_build(ctx, opts, {:built, opts[:session_id], __MODULE__})
  end

  defmodule Second do
    @moduledoc false
    @behaviour Helyx.ModelContext

    @impl true
    def build(ctx, opts),
      do: Helyx.Tool.AgentTest.send_build(ctx, opts, {:built, opts[:session_id], __MODULE__})

    @impl true
    def user_text(text, opts),
      do: Helyx.Tool.AgentTest.send_build(text, opts, {:user_text, opts[:session_id]})
  end

  @doc false
  def send_build(value, opts, message) do
    if pid = Process.whereis(:"#{opts[:core]}_builds"), do: send(pid, message)
    value
  end

  setup %{tmp_dir: dir} do
    plugins = [
      Fake,
      Report,
      Helyx.Tool.Agent,
      Helyx.Tool.Question,
      Helyx.Tool.ToolSearch,
      Helyx.Tool.Read,
      Helyx.Test.Tool.Block,
      Kept
    ]

    {core, _dir} = start_core(dir, nil, plugins)
    %{core: core}
  end

  defp start_core(dir, sub, plugins, extra \\ []) do
    core = :"core_#{System.unique_integer([:positive])}"
    sessions_dir = if sub, do: Path.join(dir, sub), else: dir
    opts = [name: core, plugins: plugins, sessions_dir: sessions_dir] ++ extra
    start_supervised!({Helyx.Core, opts}, id: core)
    {core, sessions_dir}
  end

  defp agent(id, prompt \\ "the task"),
    do: %ToolCall{id: id, name: "agent", arguments: %{"description" => "t", "prompt" => prompt}}

  # Parent and children share one Fake model script consumed in call order.
  defp parent(core, dir, responses, opts \\ []) do
    model = "agent_#{System.unique_integer([:positive])}"
    :ok = Fake.script(core, model, responses)
    {provider, opts} = Keyword.pop(opts, :provider, "fake")
    {:ok, session} = Sessions.start(core, [model: "#{provider}/#{model}", cwd: dir] ++ opts)
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    session
  end

  # Gate.open/0 registers self(), so call block/0 at most once per test.
  defp block,
    do: [%ToolCall{id: "b1", name: "block", arguments: %{"to" => Helyx.Test.Gate.open()}}]

  defp results(events),
    do: for(%{message: m} <- Helyx.Test.Events.of_type(events, :tool_execution_end), do: m)

  defp one_result do
    assert [result] = results(collect_until(:turn_end))
    {result.is_error, Message.text(result)}
  end

  defp child_id(session, call_id), do: Sessions.child_id(session.id, call_id)
  defp child_pid(core, id), do: Session.pid(%Session{id: id, core: core})

  defp child_jsonl(core, session, call_id) do
    {:ok, jsonl} = Store.export_jsonl(Helyx.Core.store(core), child_id(session, call_id))
    jsonl
  end

  test "returns child text, persists parent link, and stops child", %{core: core, tmp_dir: dir} do
    session = parent(core, dir, [[agent("c1")], ["child ", "answer"], ["Done."]])
    assert one_result() == {false, "child answer"}

    id = child_id(session, "c1")
    assert child_pid(core, id) == nil

    store = Helyx.Core.store(core)
    assert {:ok, meta} = Store.find(store, id)
    assert meta.parent == %{session_id: session.id, call_id: "c1"}
    assert meta.model == snapshot(session).model
    assert meta.cwd == dir
    assert {:ok, [summary], nil} = Store.list_saved(store, :all, 50)
    assert summary.id == session.id
  end

  test "strips disallowed and parent-excluded tools from child", %{core: core, tmp_dir: dir} do
    disallowed = [
      agent("c2"),
      %ToolCall{id: "q1", name: "question", arguments: %{"questions" => []}},
      %ToolCall{id: "s1", name: "tool_search", arguments: %{"query" => "x"}}
    ]

    session = parent(core, dir, [[agent("c1")], disallowed, ["no disallowed"], ["Done."]])
    assert one_result() == {false, "no disallowed"}
    jsonl = child_jsonl(core, session, "c1")
    for name <- ~w(agent question tool_search), do: assert(jsonl =~ "unknown tool: #{name}")
    :ok = Sessions.stop(session)

    read = %ToolCall{id: "r1", name: "read", arguments: %{"path" => "x"}}
    script = [[agent("c1")], [read], ["no read"], ["Done."]]
    restricted = parent(core, dir, script, tools: ["agent"])
    assert one_result() == {false, "no read"}
    assert child_jsonl(core, restricted, "c1") =~ "unknown tool: read"
  end

  defmodule NativeParent do
    @moduledoc false
    @behaviour Helyx.Provider
    @impl true
    def id, do: "natparent"
    @impl true
    def init(model, _tools, opts), do: {:ok, Helyx.Provider.Loop.new(__MODULE__, model, opts)}
    @impl true
    defdelegate request(req, from, state), to: Helyx.Provider.Loop
    @impl true
    defdelegate info(msg, state), to: Helyx.Provider.Loop
    def stream(model, context, opts), do: Fake.stream(model, context, opts)
  end

  test "child inherits parent modes and providers, and unrestricted native parents still work", %{
    core: core,
    tmp_dir: dir
  } do
    session =
      parent(
        core,
        dir,
        [[agent("c1")], ["child"], ["Done."]],
        provider: "report",
        provider_opts: [report: self()],
        permission_mode: :supervised,
        interaction_mode: :plan,
        providers: ["report"],
        tools: ["agent"]
      )

    assert one_result() == {false, "child"}
    child = child_id(session, "c1")
    assert_receive {:init, ^child, opts}
    assert opts[:permission_mode] == :supervised
    assert opts[:interaction_mode] == :plan

    {:ok, meta} = Store.find(Helyx.Core.store(core), child)
    assert meta.limits.tools == []
    assert meta.limits.permission_mode == :supervised
    assert meta.limits.interaction_mode == :plan
    assert meta.limits.providers == ["report"]

    {nat_core, d} =
      start_core(dir, "nat", [Fake, NativeParent, Helyx.Tool.Agent, Helyx.Tool.Read])

    nat = parent(nat_core, d, [[agent("c1")], ["from child"], ["Done."]], provider: "natparent")
    assert one_result() == {false, "from child"}
    assert {:ok, _} = Store.find(Helyx.Core.store(nat_core), child_id(nat, "c1"))
  end

  # #797: child init/3 inherits parent provider_opts across start and resume.
  test "forwards parent provider_opts across start and resume", %{core: core, tmp_dir: dir} do
    provider_opts = [persist: false, report: self()]
    script = [[agent("c1")], ["child"], ["Done."], [agent("c2")], ["again"], ["Done."]]
    session = parent(core, dir, script, provider: "report", provider_opts: provider_opts)

    assert one_result() == {false, "child"}
    child = child_id(session, "c1")
    assert_receive {:init, ^child, opts}
    assert Keyword.take(opts, [:persist, :report]) == provider_opts

    :ok = Sessions.stop(session)
    resume_opts = [id: session.id, provider_opts: [report: self()]]
    {:ok, resumed, _origin} = Sessions.resume(core, resume_opts)
    {:ok, _snapshot, _ref} = Session.subscribe(resumed)
    :ok = Session.prompt(resumed, "more")

    assert one_result() == {false, "again"}
    child = child_id(session, "c2")
    assert_receive {:init, ^child, opts}
    assert Keyword.take(opts, [:persist, :report]) == [report: self()]
  end

  # #854: child inherits parent ModelContext and uses product origin (no user_text expansion).
  test "inherits ModelContext and skips user_text on child prompts", %{tmp_dir: dir} do
    {core, d} = start_core(dir, "context", [Fake, Helyx.Tool.Agent, First, Second])
    Process.register(self(), :"#{core}_builds")
    script = [[agent("c1", "/skill do it")], ["child"], ["Done."]]
    session = parent(core, d, script, model_context: Second)

    assert one_result() == {false, "child"}
    parent_id = session.id
    child = child_id(session, "c1")
    assert_receive {:built, ^parent_id, Second}
    assert_receive {:built, ^child, Second}
    refute_received {:built, _id, First}
    assert_receive {:user_text, ^parent_id}
    refute_received {:user_text, _child}
  end

  test "rejects bad args, bad or dup ids, and reports turn errors", %{core: core, tmp_dir: dir} do
    bad = %ToolCall{id: "bad", name: "agent", arguments: %{"description" => "x", "prompt" => 1}}
    long_id = String.duplicate("a", 257)

    script =
      [[bad], ["Done."], [agent(long_id)], ["Done."]] ++
        [[agent("c1")], ["first"], ["Done."], [agent("c1")], ["Done."], [agent("c2")]]

    session = parent(core, dir, script)
    assert one_result() == {true, "prompt must be a string"}
    assert Enum.map(Sessions.list_live(core), & &1.id) == [session.id]

    :ok = Session.prompt(session, "oversized")
    assert one_result() == {true, "agent: the session did not start: :invalid_parent"}
    assert Enum.map(Sessions.list_live(core), & &1.id) == [session.id]

    :ok = Session.prompt(session, "first")
    assert one_result() == {false, "first"}

    :ok = Session.prompt(session, "duplicate")
    assert {true, dup} = one_result()
    assert dup =~ "eexist"
    assert child_jsonl(core, session, "c1") =~ "first"

    # Script is exhausted after c2 starts, so the child turn fails with no_script.
    :ok = Session.prompt(session, "fail")
    assert {true, failed} = one_result()
    assert failed =~ ~r/\Athe turn failed: .*no_script/
  end

  test "runs concurrent calls and aborts children with parent", %{core: core, tmp_dir: dir} do
    blocked = block()
    session = parent(core, dir, [[agent("c1"), agent("c2")], blocked, blocked])

    assert_receive {:blocked, one}
    assert_receive {:blocked, two}
    assert Enum.sort([one, two]) == Enum.sort([child_id(session, "c1"), child_id(session, "c2")])

    pids = [child_pid(core, one), child_pid(core, two)]
    refs = Enum.map(pids, &Process.monitor/1)
    :ok = Session.abort(session)

    for {ref, pid} <- Enum.zip(refs, pids),
        do: assert_receive({:DOWN, ^ref, :process, ^pid, _reason})

    assert Enum.map(results(collect_until(:turn_end)), &{&1.is_error, Message.text(&1)}) == [
             {true, "aborted"},
             {true, "aborted"}
           ]

    parent_id = session.id

    for call_id <- ["c1", "c2"] do
      id = child_id(session, call_id)

      assert {:ok, %{parent: %{session_id: ^parent_id, call_id: ^call_id}}} =
               Store.find(Helyx.Core.store(core), id)
    end
  end

  test "ends child on parent stop, parent crash, and Core stop", %{core: core, tmp_dir: dir} do
    blocked = block()

    triggers = [
      fn session -> :ok = Sessions.stop(session) end,
      fn session -> Process.exit(Session.pid(session), :kill) end,
      fn _session -> :ok = stop_supervised(core) end
    ]

    for trigger <- triggers do
      session = parent(core, dir, [[agent("c1")], blocked])
      id = child_id(session, "c1")
      assert_receive {:blocked, ^id}
      pid = child_pid(core, id)
      ref = Process.monitor(pid)
      trigger.(session)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end
  end

  # #752: child stop leaves :kept held, so parent stop reports the child as unreleased.
  test "reports child whose stop left a handle held", %{core: core, tmp_dir: dir} do
    kept = [%ToolCall{id: "k1", name: "kept", arguments: %{"to" => Helyx.Test.Gate.open()}}]
    session = parent(core, dir, [[agent("c1")], kept])
    id = child_id(session, "c1")
    assert_receive {:blocked, ^id}
    pid = child_pid(core, id)
    ref = Process.monitor(pid)

    {result, log} = with_log(fn -> Sessions.stop(session) end)
    assert {:error, {:not_released, [{%Session{id: ^id}, _owner}]}} = result
    assert log =~ ":kept"
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  test "killed child errors and cleanup spares resumed child", %{core: core, tmp_dir: dir} do
    blocked = block()
    session = parent(core, dir, [[agent("c1")], blocked, blocked, ["Done."]])
    id = child_id(session, "c1")
    assert_receive {:blocked, ^id}
    pid = child_pid(core, id)
    ref = Process.monitor(pid)

    # Suspend subagent owner while killing child and resuming a replacement with the same id.
    [owner] =
      for task <- Task.Supervisor.children(Helyx.Core.task_supervisor(core)),
          {:dictionary, dict} <- [Process.info(task, :dictionary)],
          match?({Helyx.Subagent, _, _}, dict[:"$initial_call"]),
          do: task

    true = :erlang.suspend_process(owner)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    {:ok, replacement, _origin} = Sessions.resume(core, id: id)
    :ok = Session.prompt(replacement, "more")
    assert_receive {:blocked, ^id}
    new_pid = Session.pid(replacement)

    true = :erlang.resume_process(owner)
    # A killed child has no stop report, so it stays held (#752).
    assert one_result() == {true, "a resource of the call could not be released"}
    assert Process.alive?(new_pid)
    assert [%{status: :running}] = for(i <- Sessions.list_live(core), i.id == id, do: i)
  end

  test "returns cap error when Core is full and parent continues", %{core: core, tmp_dir: dir} do
    for _ <- 1..63, do: {:ok, _} = Sessions.start(core, model: "fake/echo", cwd: dir)
    _session = parent(core, dir, [[agent("c1")], ["Done."]])
    events = collect_until(:turn_end)

    assert [result] = results(events)
    assert result.is_error == true
    assert Message.text(result) =~ "do this task yourself"
    assert Message.text(List.last(messages(events))) == "Done."
  end

  test "ends unattended parent on child turn inactivity deadline", %{tmp_dir: dir} do
    {core, _d} =
      start_core(dir, "inactivity", [Fake, Report, Helyx.Tool.Agent],
        turn_inactivity_ms: 120,
        idle_stop_ms: 80
      )

    :ok = Fake.script(core, "hang", [[agent("c1", "hang")], ["Done."]])
    opts = [model: "report/hang", cwd: dir, provider_opts: [notify: self()]]
    {:ok, session} = Sessions.start(core, opts)
    parent_pid = Session.pid(session)
    parent_ref = Process.monitor(parent_pid)
    :ok = Session.prompt(session, "go")

    assert_receive {:child_stream, stream_pid}, wait_ms()
    stream_ref = Process.monitor(stream_pid)
    assert_receive {:DOWN, ^stream_ref, :process, ^stream_pid, _reason}, wait_ms()
    assert_receive {:DOWN, ^parent_ref, :process, ^parent_pid, {:shutdown, :idle}}, wait_ms()

    assert {:ok, resumed, _origin} = Sessions.resume(core, id: session.id)
    {:ok, snap, _ref} = Session.subscribe(resumed)
    assert snap.turn == nil
    tool_result = Enum.find(snap.messages, &(&1.role == :tool_result))
    assert tool_result.is_error == true
    assert Message.text(tool_result) =~ "the turn failed:"
    assert Message.text(List.last(snap.messages)) == "Done."
  end
end
