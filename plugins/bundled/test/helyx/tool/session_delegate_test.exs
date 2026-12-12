defmodule Helyx.Tool.SessionDelegateTest.Gate do
  @moduledoc false
  # Sends `{:gated, session_id, pid}` to the process registered as `to`, then
  # waits for `:go`, so a test decides when a turn goes on.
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
  # `session_delegate` over a Hub. Not async: the tools read the application
  # env of `helyx_plugins`.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1, wait_until: 1]

  alias Helyx.{Event, Hub, Message, Session}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Tool.SessionDelegateTest.Gate

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    plugins = [Fake, Gate, Helyx.Tool.Question, Helyx.Tool.SessionDelegate]

    start_supervised!(
      {Helyx.Core, [name: core, plugins: plugins, sessions_dir: data]},
      id: :core
    )

    hub = start_supervised!({Hub, [core: core, default_owner: "owner"]}, id: :hub)
    {:ok, %{id: ann}} = Hub.add_user(hub, "ann")

    Application.put_env(:helyx_plugins, :coordinator_hubs, %{core => hub})
    Application.put_env(:helyx_plugins, :coordinator_modes, %{"echo" => [model: "fake/echo"]})

    gate = :"gate_#{System.unique_integer([:positive])}"
    Process.register(self(), gate)

    on_exit(fn ->
      Application.delete_env(:helyx_plugins, :coordinator_hubs)
      Application.delete_env(:helyx_plugins, :coordinator_modes)
    end)

    %{core: core, hub: hub, ann: ann, dir: dir, gate: Atom.to_string(gate)}
  end

  defp call(name, args),
    do: %ToolCall{id: "c#{System.unique_integer([:positive])}", name: name, arguments: args}

  defp delegate(args), do: call("session_delegate", Map.merge(%{"prompt" => "do the task"}, args))
  defp gate(context), do: call("gate", %{"to" => context.gate})

  # A scripted model that answers each call with the next response.
  defp scripted(context, responses) do
    model = "m#{System.unique_integer([:positive])}"
    :ok = Fake.script(context.core, model, responses)
    "fake/" <> model
  end

  # A parent session of ann that runs `responses`, subscribed by the test.
  defp parent(context, responses) do
    opts = [model: scripted(context, responses), cwd: context.dir]
    {:ok, session} = Hub.start_session(context.hub, context.ann, opts)
    {:ok, _, _} = Session.subscribe(session)
    session
  end

  defp launched(events) do
    [%Message{is_error: false} = result | _] =
      for %Event{type: :tool_execution_end, data: %{message: m}} <- events,
          m.tool_name == "session_delegate",
          do: m

    JSON.decode!(Message.text(result))
  end

  defp user_texts(events),
    do:
      for(
        %Event{type: :message_end, data: %{message: %Message{role: :user} = m}} <- events,
        do: Message.text(m)
      )

  defp watchers(core) do
    for pid <- Task.Supervisor.children(Helyx.Core.task_supervisor(core)),
        match?({Helyx.Coordinator.DelegateWatcher, _}, :proc_lib.get_label(pid)),
        do: pid
  end

  test "the launch returns at once; the idle parent wakes with the outcome", context do
    child = scripted(context, [[gate(context)], ["The answer is 42."]])

    parent =
      parent(context, [
        [delegate(%{"title" => "compute", "model" => child})],
        ["Delegated."],
        ["Thanks."]
      ])

    :ok = Session.prompt(parent, "go")
    first = collect_until(:turn_end)
    info = launched(first)
    id = info["session_id"]

    assert %{"status" => "running", "model" => ^child, "cwd" => cwd, "title" => "compute"} = info
    assert cwd == context.dir
    assert info["hint"] =~ "do not poll it"
    assert_receive {:gated, ^id, pid}

    # The parent turn ended while the child still runs: no wait, no poll.
    assert is_pid(Session.pid(%Session{id: id, core: context.core}))
    send(pid, :go)

    woken = collect_until(:turn_end)

    assert [text] = user_texts(woken)
    assert text == "Delegated task #{id} (compute) [completed]:\nThe answer is 42."
    assert [%{outcome: :done}] = for(%Event{type: :turn_end, data: d} <- woken, do: d)
    wait_until(fn -> watchers(context.core) == [] end)
  end

  test "a child that ends while the parent is busy comes as a follow-up after the turn",
       context do
    child = scripted(context, [["Child done."]])

    parent =
      parent(context, [
        [delegate(%{"model" => child})],
        [gate(context)],
        ["Parent done."],
        ["Woken."]
      ])

    :ok = Session.prompt(parent, "go")
    assert_receive {:gated, parent_id, pid}, 5_000
    assert parent_id == parent.id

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

    second = collect_until(:turn_end)
    assert [text] = user_texts(second)
    assert text == "Delegated task #{id} [completed]:\nChild done."
    wait_until(fn -> watchers(context.core) == [] end)
  end

  describe "a child that does not complete" do
    test "a failed turn wakes the parent with [failed]", context do
      parent =
        parent(context, [[delegate(%{"model" => "fake/no_such_script"})], ["Ok."], ["Seen."]])

      :ok = Session.prompt(parent, "go")
      id = launched(collect_until(:turn_end))["session_id"]

      [text] = user_texts(collect_until(:turn_end))
      assert text =~ "Delegated task #{id} [failed]:\n"
      wait_until(fn -> watchers(context.core) == [] end)
    end

    test "an aborted turn wakes the parent with [aborted]", context do
      child = scripted(context, [[gate(context)]])
      parent = parent(context, [[delegate(%{"model" => child})], ["Ok."], ["Seen."]])
      :ok = Session.prompt(parent, "go")
      id = launched(collect_until(:turn_end))["session_id"]
      assert_receive {:gated, ^id, _pid}

      :ok = Session.abort(%Session{id: id, core: context.core})

      [text] = user_texts(collect_until(:turn_end))
      assert text =~ "Delegated task #{id} [aborted]:\n"
      wait_until(fn -> watchers(context.core) == [] end)
    end

    @tag :capture_log
    test "a crash wakes the parent with [failed], and the watcher ends", context do
      child = scripted(context, [[gate(context)]])
      parent = parent(context, [[delegate(%{"model" => child})], ["Ok."], ["Seen."]])
      :ok = Session.prompt(parent, "go")
      id = launched(collect_until(:turn_end))["session_id"]
      assert_receive {:gated, ^id, _pid}
      assert [_watcher] = watchers(context.core)

      Process.exit(Session.pid(%Session{id: id, core: context.core}), :kill)

      [text] = user_texts(collect_until(:turn_end))
      assert text == "Delegated task #{id} [failed]:\nthe task session crashed"
      wait_until(fn -> watchers(context.core) == [] end)
    end
  end

  test "an open ask wakes the parent with [waiting]; the answer then wakes it with [completed]",
       context do
    option = fn label -> %{"label" => label, "description" => label} end

    ask =
      call("question", %{
        "questions" => [
          %{
            "question" => "Which one?",
            "header" => "Pick",
            "options" => [option.("A"), option.("B")]
          }
        ]
      })

    child = scripted(context, [[gate(context)], [ask], ["Picked."]])

    parent =
      parent(context, [
        [delegate(%{"model" => child})],
        ["Ok."],
        ["Waiting seen."],
        ["Done seen."]
      ])

    :ok = Session.prompt(parent, "go")
    id = launched(collect_until(:turn_end))["session_id"]
    assert_receive {:gated, ^id, gate_pid}

    test = self()
    answerer = Task.async(fn -> answer_asks(%Session{id: id, core: context.core}, test) end)
    assert_receive :answering
    send(gate_pid, :go)

    [waiting] = user_texts(collect_until(:turn_end))
    assert waiting =~ "Delegated task #{id} [waiting]:\nthe task waits on an open ask (question)"
    assert waiting =~ "Which one?"

    send(answerer.pid, :answer)
    [done] = user_texts(collect_until(:turn_end))
    assert done == "Delegated task #{id} [completed]:\nPicked."
    Task.shutdown(answerer)
    wait_until(fn -> watchers(context.core) == [] end)
  end

  # Subscribes to `session` as a client that answers asks, and answers the
  # first ask when the test sends `:answer`.
  defp answer_asks(session, test) do
    {:ok, _, _} = Session.subscribe(session, answers: true)
    send(test, :answering)
    ask_id = await_ask()

    receive do
      :answer -> :ok = Session.answer(session, ask_id, %{"answers" => [["A"]]})
    end

    Process.sleep(:infinity)
  end

  defp await_ask do
    receive do
      {:helyx_event, %Event{type: :ask, data: %{ask_id: ask_id}}} -> ask_id
    end
  end

  test "with mode echo and no model, the mode's model runs", context do
    parent =
      parent(context, [
        [delegate(%{"mode" => "echo", "prompt" => "ping pong"})],
        ["Ok."],
        ["Seen."]
      ])

    :ok = Session.prompt(parent, "go")
    info = launched(collect_until(:turn_end))
    assert info["model"] == "fake/echo"

    [text] = user_texts(collect_until(:turn_end))
    assert text == "Delegated task #{info["session_id"]} [completed]:\nping pong"
  end

  test "notify_parent false sets no watcher and wakes no one", context do
    parent =
      parent(context, [[delegate(%{"mode" => "echo", "notify_parent" => false})], ["Ok."]])

    :ok = Session.prompt(parent, "go")
    info = launched(collect_until(:turn_end))
    assert info["notify_parent"] == false
    assert info["hint"] =~ "session_wait"
    refute_receive {:helyx_event, %Event{type: :turn_start}}, 300
    assert watchers(context.core) == []
  end

  test "bad input is refused at entry and starts nothing", context do
    calls = [
      delegate(%{"model" => "no-slash"}),
      delegate(%{"folder" => "relative"}),
      delegate(%{"mode" => "nope"}),
      delegate(%{"title" => String.duplicate("t", 121)}),
      delegate(%{"prompt" => ""}),
      delegate(%{"worktree" => %{"branch" => "Bad"}})
    ]

    parent = parent(context, Enum.map(calls, &[&1]) ++ [["Done."]])
    :ok = Session.prompt(parent, "go")

    texts =
      for %Event{type: :tool_execution_end, data: %{message: m}} <- collect_until(:turn_end),
          do: Message.text(m)

    assert Enum.at(texts, 0) =~ "the model must be provider/model"
    assert Enum.at(texts, 1) =~ "the folder must be the absolute path"
    assert Enum.at(texts, 2) =~ "no mode nope"
    assert Enum.at(texts, 3) =~ "title"
    assert Enum.at(texts, 4) =~ "prompt"
    assert Enum.at(texts, 5) =~ "the branch must be"
    assert length(Helyx.Sessions.list_live(context.core)) == 1
  end

  test "with worktree, the child runs in a new worktree and the parent still wakes", context do
    repo = Path.join(context.dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init"])
    git!(repo, ["commit", "--allow-empty", "-m", "one"])
    root = Path.join(context.dir, "worktrees")
    previous = Application.get_env(:helyx_plugins, :worktree_root)
    Application.put_env(:helyx_plugins, :worktree_root, root)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:helyx_plugins, :worktree_root, previous),
        else: Application.delete_env(:helyx_plugins, :worktree_root)
    end)

    args = %{"mode" => "echo", "folder" => repo, "worktree" => %{"branch" => "task"}}
    parent = parent(context, [[delegate(args)], ["Ok."], ["Seen."]])
    :ok = Session.prompt(parent, "go")
    info = launched(collect_until(:turn_end))

    assert info["branch"] == "helyx/task"
    assert String.starts_with?(info["cwd"], root)
    assert File.dir?(info["cwd"])

    [text] = user_texts(collect_until(:turn_end))
    assert text =~ "Delegated task #{info["session_id"]} [completed]"
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end
end
