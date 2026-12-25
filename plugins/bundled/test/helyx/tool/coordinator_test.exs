defmodule Helyx.Tool.CoordinatorTest.NativeReader do
  @moduledoc false
  use Helyx.Provider.Loop

  alias Helyx.Message
  alias Helyx.Message.ToolCall

  @impl Helyx.Provider
  def id, do: "natread"
  @impl Helyx.Provider
  def native_tools?, do: true

  @impl Helyx.Provider.Loop
  def stream(sid, %Helyx.Context{messages: [m]}, _opts) do
    if Message.text(m) =~ "what was said?" do
      {:ok, [{:text_delta, "Native answer."}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
    else
      tc = %ToolCall{
        id: "nr1",
        name: "session_read",
        arguments: %{"id" => sid, "question" => "what was said?"}
      }

      {:ok, [{:tool_call, tc}, {:done, %{stop_reason: :tool_use, usage: nil}}]}
    end
  end

  def stream(_sid, _ctx, _opts),
    do: {:ok, [{:text_delta, "done"}, {:done, %{stop_reason: :end_turn, usage: nil}}]}
end

defmodule Helyx.Tool.CoordinatorTest do
  # The coordinator tools over a Hub (`docs/features/coordinator.md`).
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, wait_until: 1]
  import Helyx.Test.HubWake, only: [in_hub: 2]

  alias Helyx.{Coordinator, Event, Hub, Message, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Test.Tool.Block
  alias Helyx.Tool.CoordinatorTest.NativeReader

  @moduletag :tmp_dir

  @missing "AAAAAAAAAAAA"
  @tools [
    Helyx.Tool.SessionCreate,
    Helyx.Tool.SessionSend,
    Helyx.Tool.SessionRead,
    Helyx.Tool.SessionWait,
    Helyx.Tool.Schedule,
    Helyx.Tool.ScheduleList,
    Helyx.Tool.ScheduleDelete
  ]

  setup %{tmp_dir: dir} = context do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)
    core = :"core_#{System.unique_integer([:positive])}"
    hub_name = :"hub_#{System.unique_integer([:positive])}"
    wt_root = Path.join(dir, "worktrees")
    core_opts = if ms = context[:idle_stop_ms], do: [idle_stop_ms: ms], else: []

    plugin_config = %{
      coordinator_hubs: %{core => hub_name},
      worktree_root: wt_root,
      coordinator_modes: %{
        "echo" => [model: "fake/echo", tools: []],
        "broken" => [tools: "all"]
      }
    }

    opts =
      [
        name: core,
        plugins: [Fake, Block | @tools],
        sessions_dir: data,
        plugin_config: plugin_config
      ] ++ core_opts

    start_supervised!({Helyx.Core, opts}, id: :core)

    hub_opts = [
      name: hub_name,
      core: core,
      default_owner: "owner",
      max_live_sessions: context[:max_live] || 64
    ]

    hub = start_supervised!(Supervisor.child_spec({Hub, hub_opts}, id: :hub))
    {:ok, [%{id: owner}]} = Hub.users(hub)
    {:ok, %{id: ann}} = Hub.add_user(hub, "ann")
    {:ok, %{id: bob}} = Hub.add_user(hub, "bob")

    %{core: core, hub: hub, owner: owner, ann: ann, bob: bob, dir: dir, wt_root: wt_root}
  end

  # Runs `calls` in one Hub coordinator session (nil user: default owner).
  defp coordinate(ctx, user, calls, extra \\ []),
    do: ctx |> coordinator(user || ctx.owner, calls, extra) |> run()

  defp coordinator(ctx, user, calls, extra \\ []) do
    model = "coord_#{System.unique_integer([:positive])}"
    :ok = Fake.script(ctx.core, model, Enum.map(calls, &[&1]) ++ extra ++ [["Done."]])
    start_session(ctx, user, "fake/#{model}")
  end

  defp start_session(ctx, user, model) do
    opts = [model: model, cwd: ctx.dir]

    {:ok, session} =
      if user, do: Hub.start_session(ctx.hub, user, opts), else: Sessions.start(ctx.core, opts)

    session
  end

  # Runs a turn in a Task so subscription events never leak to the test mailbox.
  defp turn(session, text) do
    Task.await(
      Task.async(fn ->
        {:ok, _, _} = Session.subscribe(session)
        :ok = Session.prompt(session, text)
        collect_until(:turn_end)
      end),
      :infinity
    )
  end

  defp run(session), do: results(turn(session, "go"))

  defp results(events),
    do: for(%Event{type: :tool_execution_end, data: %{message: m}} <- events, do: m)

  defp call(name, args),
    do: %ToolCall{id: "c#{System.unique_integer([:positive])}", name: name, arguments: args}

  defp create(args),
    do: call("session_create", Map.merge(%{"mode" => "echo", "prompt" => "hello there"}, args))

  defp created_id(%Message{is_error: false} = result) do
    [_, id] = Regex.run(~r/^session (\S+) started/, Message.text(result))
    id
  end

  defp echo_session(ctx, user) do
    session = start_session(ctx, user, "fake/echo")
    turn(session, "first words")
    session
  end

  # A session whose turn is held by a blocked call; sends `{:blocked, id}` to the test.
  defp blocked_session(ctx, user) do
    holder = :"block_#{System.unique_integer([:positive])}"
    Process.register(self(), holder)
    model = "block_#{System.unique_integer([:positive])}"
    :ok = Fake.script(ctx.core, model, [[call("block", %{"to" => Atom.to_string(holder)})]])
    start_session(ctx, user, "fake/#{model}")
  end

  defp messages(session) do
    Task.await(
      Task.async(fn ->
        {:ok, snapshot, _} = Session.subscribe(session)
        snapshot.messages
      end)
    )
  end

  defp live_by_id(core, id), do: Enum.filter(Sessions.list_live(core), &(&1.id == id))

  describe "session_create" do
    test "starts sessions with mode, thread record, empty prompt, and worktrees", ctx do
      dir = ctx.dir
      coord = coordinator(ctx, ctx.ann, [create(%{"folder" => dir})])
      coord_id = coord.id
      [result] = run(coord)
      id = created_id(result)
      assert Message.text(result) =~ "and it got the prompt"
      assert Hub.owner(ctx.hub, id) == {:ok, ctx.ann}
      assert is_pid(Session.pid(%Session{id: id, core: ctx.core}))
      assert [%{cwd: ^dir, model: "fake/echo"}] = live_by_id(ctx.core, id)

      assert {:ok, %{parent_id: ^coord_id, parent_kind: "thread"}} =
               in_hub(ctx.hub, & &1.store.record(&1.db, id))

      [empty] = coordinate(ctx, nil, [create(%{"folder" => dir, "prompt" => ""})])
      refute empty.is_error
      assert Message.text(empty) =~ ~r/^session \S+ started in .* with the mode echo\.$/

      files = %{"apps/web/keep" => "", ".helyx/worktree-setup" => "echo ok\n"}
      repo = git_repo(Path.join(dir, "repo"), files)
      sub = Path.join(repo, "apps/web")

      [rooted, nested] =
        coordinate(ctx, ctx.ann, [
          create(%{"folder" => repo, "worktree" => %{"branch" => "task"}}),
          create(%{"folder" => sub, "worktree" => %{"branch" => "nested"}})
        ])

      refute rooted.is_error
      refute nested.is_error
      rooted_text = Message.text(rooted)
      assert rooted_text =~ "on the branch helyx/task (setup ran)"
      [_, root] = Regex.run(~r/in the worktree (\S+) on the branch helyx\/task/, rooted_text)

      [_, path] =
        Regex.run(~r/in the worktree (\S+) on the branch helyx\/nested/, Message.text(nested))

      refute path == root
      assert File.dir?(root)
      assert [%{cwd: ^root}] = live_by_id(ctx.core, created_id(rooted))
      assert [%{cwd: nested_cwd}] = live_by_id(ctx.core, created_id(nested))
      assert nested_cwd == Path.join(path, "apps/web")
    end

    test "refuses bad mode, folder, or worktree arguments and starts nothing", ctx do
      dir = ctx.dir
      repo = git_repo(Path.join(dir, "repo"))
      f = &create(%{"folder" => &1})
      m = &create(%{"folder" => dir, "mode" => &1})
      wt = &create(%{"folder" => dir, "worktree" => &1})

      cases = [
        {m.("nope"), "no mode nope; the modes are: broken, echo"},
        {f.("relative/folder"), "the folder must be the absolute path"},
        {f.(Path.join(dir, "missing")), "the folder must be the absolute path"},
        {m.("broken"), "the mode broken is not set up right"},
        {call("session_create", %{"mode" => "echo", "folder" => 1, "prompt" => ""}),
         "folder must be a string"},
        {create(%{"folder" => repo, "mode" => "nope", "worktree" => %{"branch" => "none"}}),
         "no mode nope"},
        {wt.(%{"branch" => "task", "extra" => 1}), "worktree.extra is not an argument"},
        {wt.(%{}), "worktree.branch is required"},
        {wt.(%{"branch" => "Bad"}), "the branch must be 1 to 64 bytes"}
      ]

      results = coordinate(ctx, ctx.ann, Enum.map(cases, &elem(&1, 0)))
      assert length(results) == length(cases)

      for {result, {_call, expected}} <- Enum.zip(results, cases) do
        assert result.is_error, expected
        assert Message.text(result) =~ expected
      end

      refute File.exists?(ctx.wt_root)
      assert length(Sessions.list_live(ctx.core)) == 1
    end

    @tag max_live: 2
    test "enforces the user's cap and names the worktree that stays on cap failure", ctx do
      repo = git_repo(Path.join(ctx.dir, "repo"))

      [first, second, wt_fail] =
        coordinate(ctx, ctx.ann, [
          create(%{"folder" => ctx.dir}),
          create(%{"folder" => ctx.dir}),
          create(%{"folder" => repo, "worktree" => %{"branch" => "left"}})
        ])

      refute first.is_error
      assert second.is_error
      assert Message.text(second) =~ "you run as many sessions as you may"
      assert wt_fail.is_error
      wt_text = Message.text(wt_fail)
      assert wt_text =~ "you run as many sessions as you may"
      [_, path] = Regex.run(~r/the worktree (\S+) on the branch helyx\/left stays/, wt_text)
      assert File.dir?(path)
    end
  end

  test "authority refuses non-Hub sessions, deleted records, removed users, and unmapped cores",
       ctx do
    model = "around_#{System.unique_integer([:positive])}"
    :ok = Fake.script(ctx.core, model, [[create(%{"folder" => ctx.dir})], ["Done."]])
    direct = start_session(ctx, nil, "fake/#{model}")
    [direct_res] = run(direct)
    assert direct_res.is_error
    assert Message.text(direct_res) =~ "this session acts for no user"
    assert length(Sessions.list_live(ctx.core)) == 1
    :ok = Sessions.stop(direct)

    secret = echo_session(ctx, nil)
    read = call("session_read", %{"id" => secret.id})
    {Helyx.Hub.Access, arg} = Hub.authority(ctx.hub)
    deleted = coordinator(ctx, ctx.ann, [read])
    auth = %{user: ctx.ann, token: nil}
    del_res = Helyx.Hub.Access.run(arg, auth, "hub.records.delete", %{"session" => deleted.id})
    assert del_res == {:ok, %{}}

    removed = coordinator(ctx, ctx.bob, [read])
    :ok = Hub.remove_user(ctx.hub, ctx.bob)

    for session <- [deleted, removed] do
      [result] = run(session)
      assert result.is_error
      assert Message.text(result) =~ "this session acts for no user"
      refute Message.text(result) =~ "first words"
    end

    unmapped_core = :"core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core,
       name: unmapped_core, plugins: [Fake | @tools], plugin_config: %{coordinator_hubs: %{}}},
      id: :unmapped_core
    )

    unmapped_model = "unmapped_#{System.unique_integer([:positive])}"

    :ok =
      Fake.script(unmapped_core, unmapped_model, [[create(%{"folder" => ctx.dir})], ["Done."]])

    {:ok, unmapped} =
      Session.start(unmapped_core, model: "fake/#{unmapped_model}", cwd: ctx.dir)

    [no_hub] = run(unmapped)
    assert no_hub.is_error
    assert Message.text(no_hub) =~ "no Hub serves this server"
  end

  describe "session_send" do
    test "prompts owned sessions (including nil disposition) and rejects bad input or others",
         ctx do
      session = echo_session(ctx, ctx.ann)
      id = session.id
      send_call = &call("session_send", &1)

      [sent] = coordinate(ctx, ctx.ann, [send_call.(%{"id" => id, "text" => "again"})])
      assert Message.text(sent) == "sent to session #{id} as prompt"
      # Wait for the echo turn to complete before issuing another prompt.
      wait_until(fn -> length(messages(session)) == 4 end)
      assert [_, _, %Message{origin: %{kind: :product}, role: :user}, _] = messages(session)

      oversized = String.duplicate("a", Session.max_text_bytes() + 1)

      [nil_disp, too_long] =
        coordinate(ctx, ctx.ann, [
          send_call.(%{"id" => id, "text" => "x", "disposition" => nil}),
          send_call.(%{"id" => id, "text" => oversized})
        ])

      assert Message.text(nil_disp) == "sent to session #{id} as prompt"
      assert too_long.is_error
      assert Message.text(too_long) =~ "text must be a string of at most"

      [other, missing, bad] =
        coordinate(ctx, ctx.bob, [
          send_call.(%{"id" => id, "text" => "x"}),
          send_call.(%{"id" => @missing, "text" => "x"}),
          send_call.(%{"id" => id, "text" => "x", "disposition" => "shout"})
        ])

      assert Message.text(other) == Message.text(missing)
      assert Message.text(other) =~ "no such session runs"
      assert Message.text(bad) =~ "disposition must be one of"
    end

    # The target's turn is held by a blocked call, so nothing races the idle stop.
    @tag idle_stop_ms: Helyx.Test.Idle.idle_ms()
    test "a session that its idle stop unloaded gets the text, and keeps the starter", ctx do
      session = blocked_session(ctx, ctx.ann)
      id = session.id
      wait_until(fn -> Session.pid(session) == nil end)

      [sent, missing] =
        coordinate(ctx, ctx.ann, [
          call("session_send", %{"id" => id, "text" => "again"}),
          call("session_send", %{"id" => @missing, "text" => "x"})
        ])

      assert Message.text(sent) == "sent to session #{id} as prompt"
      assert Message.text(missing) =~ "no such session runs"
      assert Hub.actor(ctx.hub, id) == {:ok, ctx.ann}
      assert_receive {:blocked, ^id}
    end

    test "session_send enforces caller limits and propagates the granting token", ctx do
      unrestricted = echo_session(ctx, ctx.ann)
      {:ok, token} = Hub.create_token(ctx.hub, ctx.ann, "coord")
      token_id = hd(String.split(token, "."))

      model1 = "lim_send_#{System.unique_integer([:positive])}"

      :ok =
        Fake.script(ctx.core, model1, [
          [call("session_send", %{"id" => unrestricted.id, "text" => "hi"})],
          ["Done."]
        ])

      {:ok, restricted} =
        Hub.start_session(ctx.hub, ctx.ann,
          model: "fake/#{model1}",
          cwd: ctx.dir,
          permission_mode: :supervised,
          tools: ["session_send"]
        )

      {:ok, _, _} = Session.subscribe(restricted)
      :ok = Session.prompt(restricted, "go", grant: token_id)
      [res] = results(collect_until(:turn_end))
      assert res.is_error
      assert Message.text(res) =~ "allows more than this session may grant"

      holder = :"send_tok_#{System.unique_integer([:positive])}"
      Process.register(self(), holder)
      target_model = "blk_send_#{System.unique_integer([:positive])}"

      :ok =
        Fake.script(ctx.core, target_model, [
          [call("block", %{"to" => Atom.to_string(holder)})]
        ])

      {:ok, target} =
        Hub.start_session(ctx.hub, ctx.ann,
          model: "fake/#{target_model}",
          cwd: ctx.dir,
          permission_mode: :supervised,
          tools: ["block"]
        )

      model2 = "tok_send_#{System.unique_integer([:positive])}"

      :ok =
        Fake.script(ctx.core, model2, [
          [call("session_send", %{"id" => target.id, "text" => "run"})],
          ["Done."]
        ])

      {:ok, sender} =
        Hub.start_session(ctx.hub, ctx.ann,
          model: "fake/#{model2}",
          cwd: ctx.dir,
          permission_mode: :supervised
        )

      {:ok, _, _} = Session.subscribe(sender)
      :ok = Session.prompt(sender, "go", grant: token_id)
      [sent_res] = results(collect_until(:turn_end))
      refute sent_res.is_error
      assert_receive {:blocked, target_id}
      assert target_id == target.id

      :ok = Hub.revoke_token(ctx.hub, token_id)
      assert Helyx.Test.Events.snapshot(target).turn == nil
    end
  end

  describe "session_read" do
    test "reads live and stopped transcripts, answers via child, and hides others' sessions",
         ctx do
      session = echo_session(ctx, ctx.ann)
      id = session.id
      read = &call("session_read", &1)

      [live, nil_q] =
        coordinate(ctx, ctx.ann, [read.(%{"id" => id}), read.(%{"id" => id, "question" => nil})])

      assert Message.text(nil_q) =~ "session #{id}, no turn runs"

      # The helper child shares the coordinator's model, so it takes the extra scripted response.
      question = read.(%{"id" => id, "question" => "what was said?"})
      [answer] = coordinate(ctx, ctx.ann, [question], [["Two words."]])
      assert Message.text(answer) == "Two words."

      :ok = Helyx.Core.enable_plugins(ctx.core, [NativeReader])

      {:ok, native} =
        Hub.start_session(ctx.hub, ctx.ann, cwd: ctx.dir, model: "natread/#{id}")

      {:ok, _, _} = Session.subscribe(native)
      :ok = Session.prompt(native, "go")
      [nat_res] = results(collect_until(:turn_end))
      refute nat_res.is_error
      assert Message.text(nat_res) == "Native answer."

      [other, missing] =
        coordinate(ctx, ctx.bob, [read.(%{"id" => id}), read.(%{"id" => @missing})])

      assert other.is_error and missing.is_error
      assert Message.text(other) == Message.text(missing)
      assert Message.text(other) =~ "no such session"

      :ok = Sessions.stop(session)

      [stopped, wait] =
        coordinate(ctx, ctx.ann, [read.(%{"id" => id}), call("session_wait", %{"ids" => [id]})])

      for msg <- [live, stopped] do
        text = Message.text(msg)
        assert text =~ "session #{id}, no turn runs"
        assert text =~ "user: first words"
        assert text =~ "assistant: first words"
      end

      assert Message.text(wait) =~ "no turn runs"
    end

    test "the render keeps the newest messages within the budget" do
      messages = for n <- 1..50, do: Message.user("message #{n} " <> String.duplicate("é", 100))
      snapshot = %{messages: messages, older: 0, turn: nil}

      for budget <- [300, 1_000, 5_000] do
        text = Helyx.Tool.SessionRead.render("id", snapshot, budget)
        assert byte_size(text) <= budget and String.valid?(text)
        assert text =~ "[earlier messages left out]" and text =~ "message 50"
        assert String.ends_with?(text, "\n\n")
      end

      all = Helyx.Tool.SessionRead.render("id", snapshot, 1_000_000)
      refute all =~ "left out"
      assert all =~ "message 1 "
    end
  end

  describe "session_wait" do
    test "answers at once for idle, waits for turn end, and rejects bad args or other users",
         ctx do
      idle = echo_session(ctx, ctx.ann)
      id = idle.id
      wait_call = &call("session_wait", &1)

      [nil_dl] = coordinate(ctx, ctx.ann, [wait_call.(%{"ids" => [id], "deadline" => nil})])
      assert Message.text(nil_dl) == "session #{id}: no turn runs"

      bad = [
        {wait_call.(%{"ids" => []}), "ids must be a list of 1 to 64"},
        {wait_call.(%{"ids" => List.duplicate(id, 65)}), "ids must be a list of 1 to 64"},
        {wait_call.(%{"ids" => [id], "deadline" => 0}), "deadline must be"},
        {wait_call.(%{"ids" => [id], "deadline" => 3_601}), "deadline must be"}
      ]

      calls =
        Enum.map(bad, &elem(&1, 0)) ++
          [wait_call.(%{"ids" => [id]}), wait_call.(%{"ids" => [@missing]})]

      results = coordinate(ctx, ctx.bob, calls)
      assert length(results) == length(calls)

      for {res, {_call, expected}} <- Enum.zip(results, bad) do
        assert res.is_error, expected
        assert Message.text(res) =~ expected
      end

      [other_wait, missing_wait] = Enum.drop(results, length(bad))
      assert other_wait.is_error and missing_wait.is_error
      assert Message.text(other_wait) =~ "no such session"

      assert String.replace(Message.text(other_wait), id, "X") ==
               String.replace(Message.text(missing_wait), @missing, "X")

      busy = blocked_session(ctx, ctx.ann)
      busy_id = busy.id
      :ok = Session.prompt(busy, "go")
      assert_receive {:blocked, ^busy_id}

      task =
        Task.async(fn ->
          coordinate(ctx, ctx.ann, [
            wait_call.(%{"ids" => [id]}),
            wait_call.(%{"ids" => [busy_id], "deadline" => 60})
          ])
        end)

      # Wait until session_wait subscribes before aborting the busy turn.
      wait_until(fn -> map_size(:sys.get_state(Session.pid(busy)).subscribers) == 1 end)
      :ok = Session.abort(busy)
      [first, second] = Task.await(task)
      assert Message.text(first) == "session #{id}: no turn runs"
      assert Message.text(second) == "session #{busy_id}: the turn ended (aborted)"
    end

    @tag :slow
    test "a wait past its deadline tells the model to wait again", ctx do
      busy = blocked_session(ctx, nil)
      busy_id = busy.id
      :ok = Session.prompt(busy, "go")
      assert_receive {:blocked, ^busy_id}
      started = System.monotonic_time(:millisecond)
      wait = call("session_wait", %{"ids" => [busy_id], "deadline" => 1})
      [result] = coordinate(ctx, nil, [wait])
      assert Message.text(result) =~ "within 1 s; call session_wait again"
      assert System.monotonic_time(:millisecond) - started >= 1_000
    end
  end

  test "schedule creates one-shot and recurring wake-ups and enforces Hub rules", ctx do
    id = echo_session(ctx, ctx.ann).id
    at = System.os_time(:second) + 600
    sched = &call("schedule", Map.merge(%{"id" => id, "prompt" => "wake"}, &1))

    [once, every, past] =
      coordinate(ctx, ctx.ann, [
        sched.(%{"at" => at}),
        sched.(%{"at" => at, "every" => 300}),
        sched.(%{"at" => at - 1_200})
      ])

    assert Message.text(once) =~ ~r/^schedule \S+: session #{id} at #{at} once$/
    assert Message.text(every) =~ "each 300 s"
    assert Message.text(past) =~ "at must be from now to 366 days on"

    [other] = coordinate(ctx, ctx.bob, [sched.(%{"at" => at, "prompt" => "x"})])
    assert Message.text(other) =~ "no such session runs"
  end

  test "Helyx.Coordinator.prepare_start/4 resolves options and worktree cwd; folder/1 validates",
       ctx do
    dir = ctx.dir
    env = %{core: ctx.core, context: %{model: "fake/context", session_id: "parent_1"}}
    mode_opts = [model: "fake/mode", model_context: Helyx.ModelContext.Default, tools: ["read"]]

    for {m_opts, extra, model, mctx, tools} <- [
          {[], [], "fake/context", nil, nil},
          {mode_opts, [], "fake/mode", Helyx.ModelContext.Default, ["read"]},
          {mode_opts, [model: "fake/explicit"], "fake/explicit", Helyx.ModelContext.Default,
           ["read"]}
        ] do
      opts = [
        cwd: dir,
        model: model,
        model_context: mctx,
        tools: tools,
        permission_mode: :full_access,
        interaction_mode: :default,
        thread_of: "parent_1"
      ]

      res =
        if extra == [],
          do: Coordinator.prepare_start(env, dir, m_opts),
          else: Coordinator.prepare_start(env, dir, m_opts, extra)

      assert res == {:ok, %{cwd: dir, model: model, worktree: nil, start_opts: opts}}
    end

    restricted = %{
      context: %{
        model: "fake/context",
        session_id: "parent_2",
        tools_restricted?: true,
        tools: ["session_create", "read"],
        permission_mode: :supervised,
        interaction_mode: :plan,
        max_output_tokens: 100,
        providers: ["fake"]
      }
    }

    assert {:ok, inherited} = Coordinator.prepare_start(restricted, dir, [])
    assert inherited.start_opts[:tools] == ["session_create", "read"]
    assert inherited.start_opts[:permission_mode] == :supervised
    assert inherited.start_opts[:interaction_mode] == :plan
    assert inherited.start_opts[:max_output_tokens] == 100
    assert inherited.start_opts[:providers] == ["fake"]

    assert {:ok, intersected} =
             Coordinator.prepare_start(restricted, dir, tools: ["read", "bash"])

    assert intersected.start_opts[:tools] == ["read"]

    repo = git_repo(Path.join(dir, "prep_repo"), %{"nested/pkg/keep" => ""})
    wt_opts = [worktree: %{"branch" => "shared-prep"}, hold: false]

    assert {:ok, with_wt} =
             Coordinator.prepare_start(env, Path.join(repo, "nested/pkg"), mode_opts, wt_opts)

    assert with_wt.worktree.branch == "helyx/shared-prep"
    assert String.starts_with?(with_wt.worktree.path, ctx.wt_root)
    assert with_wt.cwd == Path.join(with_wt.worktree.path, "nested/pkg")
    assert with_wt.start_opts[:cwd] == with_wt.cwd
    assert with_wt.start_opts[:thread_of] == "parent_1"

    assert Coordinator.folder(dir) == :ok

    for bad <- [".", "relative/path", Path.join(dir, "nope"), nil] do
      assert {:error, _} = Coordinator.folder(bad)
    end
  end

  defp git_repo(dir, files \\ %{}) do
    File.mkdir_p!(dir)
    git!(dir, ["init"])
    git!(dir, ["commit", "--allow-empty", "-m", "one"])

    for {rel, content} <- files do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    if files != %{} do
      git!(dir, ["add", "."])
      git!(dir, ["commit", "-m", "files"])
    end

    dir
  end

  defp git!(dir, args) do
    argv = ["-c", "user.name=t", "-c", "user.email=t@t" | args]
    {out, 0} = System.cmd("git", argv, cd: dir, stderr_to_stdout: true)
    out
  end
end
