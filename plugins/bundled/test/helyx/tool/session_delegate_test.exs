defmodule Helyx.Tool.SessionDelegateTest.Gate do
  @moduledoc false
  # Sends `{:gated, session_id, pid}` to `to`, then waits for `:go`.
  @behaviour Helyx.Tool

  @impl true
  def name, do: "gate"
  @impl true
  def description, do: "Waits for the test."
  @impl true
  def parameters, do: %{"type" => "object"}

  @impl true
  def run(%{"to" => to}, _cwd) do
    send(String.to_existing_atom(to), {:gated, Helyx.Tool.context().session_id, self()})

    receive do
      :go -> {:ok, "opened"}
    after
      10_000 -> {:error, "the test never opened the gate"}
    end
  end
end

defmodule Helyx.Tool.SessionDelegateTest do
  # `session_delegate` over a Hub.
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, wait_until: 1]

  alias Helyx.{Event, Hub, Message, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Tool.SessionDelegateTest.Gate

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    hub_name = :"hub_#{System.unique_integer([:positive])}"
    root = Path.join(dir, "worktrees")
    plugins = [Fake, Gate, Helyx.Tool.Question, Helyx.Tool.SessionDelegate]

    plugin_config = %{
      coordinator_hubs: %{core => hub_name},
      coordinator_modes: %{"echo" => [model: "fake/echo"]},
      worktree_root: root
    }

    core_opts = [
      name: core,
      plugins: plugins,
      sessions_dir: data,
      plugin_config: plugin_config
    ]

    start_supervised!({Helyx.Core, core_opts}, id: :core)

    hub = start_supervised!({Hub, name: hub_name, core: core}, id: :hub)

    gate = :"gate_#{System.unique_integer([:positive])}"
    Process.register(self(), gate)

    %{core: core, hub: hub, dir: dir, wt_root: root, gate: Atom.to_string(gate)}
  end

  defp call(name, args),
    do: %ToolCall{id: "c#{System.unique_integer([:positive])}", name: name, arguments: args}

  defp delegate(args), do: call("session_delegate", Map.merge(%{"prompt" => "do the task"}, args))
  defp gate(ctx), do: call("gate", %{"to" => ctx.gate})

  defp scripted(ctx, responses) do
    model = "m#{System.unique_integer([:positive])}"
    :ok = Fake.script(ctx.core, model, responses)
    "fake/" <> model
  end

  defp parent(ctx, responses) do
    opts = [model: scripted(ctx, responses), cwd: ctx.dir]
    {:ok, session} = Hub.start_session(ctx.hub, opts)
    {:ok, _, ref} = Session.subscribe(session)
    {session, ref}
  end

  defp launch(ctx, args, replies \\ [["Ok."], ["Seen."]]) do
    {session, ref} = parent(ctx, [[delegate(args)] | replies])
    :ok = Session.prompt(session, "go")
    {launched(collect_until(:turn_end)), {session, ref}}
  end

  defp cleanup(ctx, {parent, ref}) do
    wait_until(fn -> watchers(ctx.core) == [] end)
    _ = Sessions.stop(parent)
    Process.demonitor(ref, [:flush])
    Enum.each(Sessions.list_live(ctx.core), &Sessions.stop(%Session{id: &1.id, core: ctx.core}))
    assert Sessions.list_live(ctx.core) == []
  end

  defp launched(events) do
    [%Message{is_error: false} = result | _] =
      for %Event{type: :tool_execution_end, data: %{message: m}} <- events,
          m.tool_name == "session_delegate",
          do: m

    JSON.decode!(Message.text(result))
  end

  defp user_texts(events) do
    for %Event{type: :message_end, data: %{message: %Message{role: :user} = m}} <- events,
        do: Message.text(m)
  end

  defp next_wake, do: user_texts(collect_until(:turn_end))

  defp watchers(core) do
    for pid <- Task.Supervisor.children(Helyx.Core.task_supervisor(core)),
        match?({Helyx.Coordinator.DelegateWatcher, _}, :proc_lib.get_label(pid)),
        do: pid
  end

  test "launch returns at once, wakes idle parent, resolves mode model, and honors notify_parent",
       ctx do
    child = scripted(ctx, [[gate(ctx)], ["The answer is 42."]])
    args = %{"title" => "compute", "model" => child}
    {info, handle} = launch(ctx, args, [["Delegated."], ["Thanks."]])
    id = info["session_id"]

    assert %{"status" => "running", "model" => ^child, "cwd" => cwd, "title" => "compute"} = info
    assert cwd == ctx.dir and info["hint"] =~ "do not poll it"
    assert_receive {:gated, ^id, pid}

    # Parent turn ended while child still runs: no wait, no poll.
    assert is_pid(Session.pid(%Session{id: id, core: ctx.core}))
    send(pid, :go)

    woken = collect_until(:turn_end)
    assert user_texts(woken) == ["Delegated task #{id} (compute) [completed]:\nThe answer is 42."]
    assert [%{outcome: :done}] = for(%Event{type: :turn_end, data: d} <- woken, do: d)
    cleanup(ctx, handle)

    # Mode echo with no model runs the mode's model.
    {mode_info, mode_handle} = launch(ctx, %{"mode" => "echo", "prompt" => "ping pong"})
    assert mode_info["model"] == "fake/echo"
    assert next_wake() == ["Delegated task #{mode_info["session_id"]} [completed]:\nping pong"]
    cleanup(ctx, mode_handle)

    # notify_parent: false sets no watcher and wakes no one.
    {quiet, quiet_handle} = launch(ctx, %{"mode" => "echo", "notify_parent" => false}, [["Ok."]])
    assert quiet["notify_parent"] == false and quiet["hint"] =~ "session_wait"
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 300
    assert watchers(ctx.core) == []
    cleanup(ctx, quiet_handle)
  end

  test "a child that ends while the parent is busy comes as a follow-up after the turn", ctx do
    child = scripted(ctx, [["Child done."]])
    responses = [[delegate(%{"model" => child})], [gate(ctx)], ["Parent done."], ["Woken."]]
    {parent, _ref} = parent(ctx, responses)
    :ok = Session.prompt(parent, "go")
    parent_id = parent.id
    assert_receive {:gated, ^parent_id, pid}, 5_000

    # Wait until the child's completion queues as a follow-up before releasing the parent turn.
    wait_until(fn ->
      receive do
        {:helyx_event, %Event{type: :queue_update, data: %{follow_ups: n}}} -> n > 0
      after
        0 -> false
      end
    end)

    send(pid, :go)
    first = collect_until(:turn_end)
    id = launched(first)["session_id"]
    assert user_texts(first) == ["go"]
    assert next_wake() == ["Delegated task #{id} [completed]:\nChild done."]
    wait_until(fn -> watchers(ctx.core) == [] end)
  end

  @tag :capture_log
  test "failed, aborted, and crashed children wake the parent and clean up watchers", ctx do
    {info, handle} = launch(ctx, %{"model" => "fake/no_such_script"})
    [text] = next_wake()
    assert text =~ "Delegated task #{info["session_id"]} [failed]:\n"
    cleanup(ctx, handle)

    for mode <- [:abort, :crash] do
      {info, handle} = launch(ctx, %{"model" => scripted(ctx, [[gate(ctx)]])})
      id = info["session_id"]
      assert_receive {:gated, ^id, _pid}
      child = %Session{id: id, core: ctx.core}

      if mode == :abort do
        :ok = Session.abort(child)
        [text] = next_wake()
        assert text =~ "Delegated task #{id} [aborted]:\n"
      else
        assert [_watcher] = watchers(ctx.core)
        Process.exit(Session.pid(child), :kill)
        assert next_wake() == ["Delegated task #{id} [failed]:\nthe task session crashed"]
      end

      cleanup(ctx, handle)
    end
  end

  test "an open ask wakes the parent with [waiting]; the answer then wakes it with [completed]",
       ctx do
    opts = [%{"label" => "A", "description" => "A"}, %{"label" => "B", "description" => "B"}]
    q = %{"question" => "Which one?", "header" => "Pick", "options" => opts}
    child = scripted(ctx, [[gate(ctx)], [call("question", %{"questions" => [q]})], ["Picked."]])
    {info, _handle} = launch(ctx, %{"model" => child}, [["Ok."], ["Waiting."], ["Done."]])
    id = info["session_id"]
    assert_receive {:gated, ^id, gate_pid}

    test = self()
    answerer = Task.async(fn -> answer_asks(%Session{id: id, core: ctx.core}, test) end)
    answerer_pid = answerer.pid
    assert_receive {:answering, ^answerer_pid}
    send(gate_pid, :go)

    [waiting] = next_wake()
    assert waiting =~ "Delegated task #{id} [waiting]:\nthe task waits on an open ask (question)"
    assert waiting =~ "Which one?"

    send(answerer_pid, :answer)
    assert next_wake() == ["Delegated task #{id} [completed]:\nPicked."]
    Task.shutdown(answerer)
    wait_until(fn -> watchers(ctx.core) == [] end)
  end

  defp answer_asks(session, test) do
    {:ok, _, _} = Session.subscribe(session, answers: true)
    send(test, {:answering, self()})

    ask_id =
      receive do
        {:helyx_event, %Event{type: :ask, data: %{ask_id: id}}} -> id
      end

    receive do
      :answer -> :ok = Session.answer(session, ask_id, %{"answers" => [["A"]]})
    end

    Process.sleep(:infinity)
  end

  test "refuses bad input at entry and runs valid worktree delegations in a new worktree", ctx do
    cases = [
      {%{"model" => "no-slash"}, "the model must be provider/model"},
      {%{"folder" => "relative"}, "the folder must be the absolute path"},
      {%{"mode" => "nope"}, "no mode nope"},
      {%{"title" => String.duplicate("t", 121)}, "title"},
      {%{"prompt" => ""}, "prompt"},
      {%{"worktree" => %{"branch" => "Bad"}}, "the branch must be"}
    ]

    responses = Enum.map(cases, fn {args, _} -> [delegate(args)] end) ++ [["Done."]]
    {session, ref} = parent(ctx, responses)
    :ok = Session.prompt(session, "go")
    events = collect_until(:turn_end)
    results = for %Event{type: :tool_execution_end, data: %{message: m}} <- events, do: m
    assert length(results) == length(cases)

    for {result, {_args, expected}} <- Enum.zip(results, cases) do
      assert result.is_error, expected
      assert Message.text(result) =~ expected
    end

    assert length(Sessions.list_live(ctx.core)) == 1
    cleanup(ctx, {session, ref})

    repo = Path.join(ctx.dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init"])
    git!(repo, ["commit", "--allow-empty", "-m", "one"])

    args = %{"mode" => "echo", "folder" => repo, "worktree" => %{"branch" => "task"}}
    {info, handle} = launch(ctx, args)
    assert info["branch"] == "helyx/task" and String.starts_with?(info["cwd"], ctx.wt_root)
    assert File.dir?(info["cwd"])
    assert [text] = next_wake()
    assert text =~ "Delegated task #{info["session_id"]} [completed]"
    cleanup(ctx, handle)
  end

  test "watcher refuses to wake a parent whose permission mode broadened after delegation",
       context do
    child_model = scripted(context, [[gate(context)], ["Child done."]])

    p_model =
      scripted(context, [
        [delegate(%{"model" => child_model, "prompt" => "work"})],
        ["Delegated."],
        ["Should not run."]
      ])

    {:ok, parent} =
      Hub.start_session(context.hub,
        model: p_model,
        cwd: context.dir,
        permission_mode: :supervised
      )

    {:ok, _, _} = Session.subscribe(parent)
    :ok = Session.prompt(parent, "go")
    info = launched(collect_until(:turn_end))
    child_id = info["session_id"]
    assert_receive {:gated, ^child_id, gate_pid}

    :ok = Session.set_mode(parent, permission_mode: :full_access)
    send(gate_pid, :go)
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 150

    # A plan-mode parent that unloads before the child ends resumes in :plan and receives the wake-up.
    plan_child_model = scripted(context, [[gate(context)], ["Plan child done."]])

    plan_model =
      scripted(context, [
        [delegate(%{"model" => plan_child_model, "prompt" => "plan work"})],
        ["Delegated."],
        ["Plan woken."]
      ])

    {:ok, plan_parent} =
      Hub.start_session(context.hub,
        model: plan_model,
        cwd: context.dir,
        permission_mode: :supervised,
        interaction_mode: :plan
      )

    {:ok, _, plan_ref} = Session.subscribe(plan_parent)
    :ok = Session.prompt(plan_parent, "go")
    plan_child = launched(collect_until(:turn_end))["session_id"]
    assert_receive {:gated, ^plan_child, plan_gate}
    Process.demonitor(plan_ref, [:flush])
    :ok = Helyx.Sessions.stop(plan_parent)

    send(plan_gate, :go)
    wait_until(fn -> Session.pid(plan_parent) != nil end)
    snap_of = fn s -> Task.await(Task.async(fn -> Helyx.Test.Events.snapshot(s) end)) end
    assert snap_of.(plan_parent).interaction_mode == :plan

    wait_until(fn ->
      Enum.any?(snap_of.(plan_parent).messages, &(Message.text(&1) =~ "Plan woken."))
    end)

    # A restricted parent whose tools list includes an uninstalled tool name still wakes normally.
    p2_model =
      scripted(context, [
        [delegate(%{"mode" => "echo", "prompt" => "hello"})],
        ["Delegated."],
        ["Woken."]
      ])

    {:ok, p2} =
      Hub.start_session(context.hub,
        model: p2_model,
        cwd: context.dir,
        tools: ["session_delegate", "not_installed"]
      )

    {:ok, _, _} = Session.subscribe(p2)
    :ok = Session.prompt(p2, "go")
    _ = launched(collect_until(:turn_end))
    [text] = user_texts(collect_until(:turn_end))
    assert text =~ "hello"

    # A cwd-less parent can delegate text-only tasks without a folder, and refuses worktrees.
    p3_model =
      scripted(context, [
        [
          delegate(%{"mode" => "echo", "prompt" => "no-cwd task"}),
          delegate(%{"mode" => "echo", "prompt" => "wt task", "worktree" => %{"branch" => "b1"}})
        ],
        ["Delegated."],
        ["Woken."]
      ])

    {:ok, p3} = Hub.start_session(context.hub, model: p3_model)
    {:ok, _, _} = Session.subscribe(p3)
    :ok = Session.prompt(p3, "go")
    events = collect_until(:turn_end)

    results =
      for %Event{type: :tool_execution_end, data: %{message: m}} <- events,
          m.tool_name == "session_delegate",
          do: {m.is_error, Message.text(m)}

    assert [{false, ok_json}, {true, err_text}] = results
    refute Map.has_key?(JSON.decode!(ok_json), "cwd")
    assert err_text =~ "worktree requires a folder"
    [wake_text] = user_texts(collect_until(:turn_end))
    assert wake_text =~ "no-cwd task"
  end

  defp git!(dir, args) do
    argv = ["-c", "user.name=t", "-c", "user.email=t@t" | args]
    {out, 0} = System.cmd("git", argv, cd: dir, stderr_to_stdout: true)
    out
  end
end
