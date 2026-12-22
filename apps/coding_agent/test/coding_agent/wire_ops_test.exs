defmodule CodingAgent.WireOpsTest do
  # Product-selected WebSocket operations: Git, worktree, file, and checkpoint
  # operations (and `start` worktree creation) are off by default and enabled
  # explicitly with `CodingAgent.WireOps`.
  use ExUnit.Case, async: false

  @moduletag :integration

  alias Helyx.{Checkpoint, Hub, Worktree}
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  @moduletag :tmp_dir

  @server_token "the server token"

  setup %{tmp_dir: dir} do
    worktree_root = Path.join(dir, "worktrees")
    previous = Application.get_env(:helyx_plugins, :worktree_root)
    Application.put_env(:helyx_plugins, :worktree_root, worktree_root)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:helyx_plugins, :worktree_root, previous),
        else: Application.delete_env(:helyx_plugins, :worktree_root)
    end)

    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "--quiet"])
    git!(repo, ["config", "user.name", "t"])
    git!(repo, ["config", "user.email", "t@t"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "--quiet", "-m", "initial"])

    {:ok, existing_wt} = Worktree.create(repo, "existing", nil, hold: false)

    File.write!(Path.join(repo, "a.txt"), "edited\n")
    File.write!(Path.join(repo, "untracked.txt"), "new\n")

    %{
      dir: dir,
      data: data,
      repo: repo,
      worktree_root: worktree_root,
      existing_wt: existing_wt,
      head: git_head!(repo)
    }
  end

  test "binding validates coding parameters and file deadlines" do
    alias Helyx.Transport.WebSocket.{Extension, Ops}
    {:ok, extensions} = Extension.index([CodingAgent.WireOps], nil)
    assert Ops.deadline("files.tree", true) == 20_000
    assert Ops.deadline("files.read", true) == 20_000
    env = %{core: :none, extensions: extensions}
    assert {:ok, %{deadline: 20_000, slot?: true}} = Ops.bind(env, "files.tree", %{"cwd" => "/"})
    assert :bad_params = Ops.bind(env, "git.diff", %{"cwd" => "/", "scope" => "invalid"})

    assert :bad_params =
             Ops.bind(env, "start", %{
               "cwd" => "/",
               "worktree" => %{"branch" => "a", "extra" => true}
             })
  end

  test "default server rejects git, worktree, file, and checkpoint ops with zero side effects across absent, ordinary, revoked, and operator identities",
       context do
    # 1. Absent identity (loopback open server, no authority).
    open_core = :"open_core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: open_core, plugins: [Fake], sessions_dir: context.data},
      id: :open_core
    )

    open_ws = start_supervised!({WebSocket, core: open_core, port: 0}, id: :open_ws)
    open_socket = Client.open(WebSocket.port(open_ws))

    assert %{"ok" => true, "result" => %{"session" => open_session}} =
             Client.request(open_socket, "s0", "start", %{
               "cwd" => context.repo,
               "model" => "fake/echo"
             })

    {:ok, _} = Checkpoint.capture(context.repo, open_session, "t1", hold: false)
    File.write!(Path.join(context.repo, "a.txt"), "edited-after-checkpoint\n")

    assert_coding_rejected(open_socket, open_session, context)
    assert_zero_side_effects(context, open_core, 1)

    # 2. Hub-backed default server: ordinary user, operator, and revoked identities.
    hub_data = Path.join(context.dir, "hub_data")
    File.mkdir_p!(hub_data)
    File.chmod!(hub_data, 0o700)
    hub_core = :"hub_core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: hub_core, plugins: [Fake], sessions_dir: hub_data},
      id: :hub_core
    )

    hub =
      start_supervised!(
        {Hub, core: hub_core, default_owner: "owner", server_token: fn -> @server_token end},
        id: :hub
      )

    hub_ws =
      start_supervised!(
        {WebSocket, core: hub_core, port: 0, authority: Hub.authority(hub)},
        id: :hub_ws
      )

    port = WebSocket.port(hub_ws)

    # Operator (default owner with server token).
    operator = open_hub(port, nil)

    assert %{"ok" => true, "result" => %{"session" => owner_session}} =
             Client.request(operator, "op-start", "start", %{
               "cwd" => context.repo,
               "model" => "fake/echo"
             })

    {:ok, _} = Checkpoint.capture(context.repo, owner_session, "t1", hold: false)
    File.write!(Path.join(context.repo, "a.txt"), "edited-after-checkpoint\n")

    assert_coding_rejected(operator, owner_session, context)

    # Ordinary user.
    {:ok, %{id: ann}} = Hub.add_user(hub, "ann")
    {:ok, ann_token} = Hub.create_token(hub, ann, "laptop")
    ordinary = open_hub(port, ann_token)

    assert %{"ok" => true, "result" => %{"session" => ann_session}} =
             Client.request(ordinary, "ann-start", "start", %{
               "cwd" => context.repo,
               "model" => "fake/echo"
             })

    {:ok, _} = Checkpoint.capture(context.repo, ann_session, "t1", hold: false)
    File.write!(Path.join(context.repo, "a.txt"), "edited-after-checkpoint\n")

    assert_coding_rejected(ordinary, ann_session, context)

    # Revoked before hello -> 4401.
    {:ok, revoked_before} = Hub.create_token(hub, ann, "old")
    :ok = Hub.revoke_token(hub, hd(String.split(revoked_before, ".")))
    {:ok, refused_socket} = Client.upgrade(port)
    nonce = Client.challenge(refused_socket)

    Client.send_frame(
      refused_socket,
      Map.put(
        Client.hello(nonce, revoked_before),
        "token",
        hd(String.split(revoked_before, "."))
      )
    )

    assert {:close, 4401} = Client.recv(refused_socket)

    # Revoked while connected -> 4403 and zero side effects.
    {:ok, revoked_live} = Hub.create_token(hub, ann, "phone")
    live_socket = open_hub(port, revoked_live)
    :ok = Hub.revoke_token(hub, hd(String.split(revoked_live, ".")))

    Client.send_request(live_socket, "rev-1", "git.commit", %{
      "cwd" => context.repo,
      "message" => "should not run"
    })

    assert {:close, 4403} = Client.until_close(live_socket)

    # Regular session ops still work on the default server.
    assert %{"ok" => true, "result" => %{"sessions" => [_]}} =
             Client.request(ordinary, "ann-live", "sessions.live", %{})

    assert %{"ok" => true, "result" => %{"sessions" => [_]}} =
             Client.request(operator, "op-live", "sessions.live", %{})

    # Unknown op under authority also cleanly answers unknown_op without crashing the connection.
    assert %{"ok" => false, "error" => %{"code" => "unknown_op"}} =
             Client.request(operator, "op-bogus", "not.an.op", %{})

    assert_zero_side_effects(context, hub_core, 2)
  end

  test "a failed start retains its worktree and releases the only place for a subdirectory start",
       context do
    %{hub: hub, port: port, core: core} = serve(context, 1)
    {:ok, %{id: user}} = Hub.add_user(hub, "ann")
    {:ok, token} = Hub.create_token(hub, user, "phone")
    ann = open_hub(port, token)
    repo = context.repo
    cwd = Path.join(repo, "nested")
    File.mkdir_p!(cwd)
    File.write!(Path.join(cwd, "file"), "content")

    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "nested file"])

    assert %{"error" => %{"code" => "unknown_provider"}} =
             req(ann, "start", %{
               "cwd" => cwd,
               "model" => "missing/echo",
               "worktree" => %{"branch" => "retained"}
             })

    {:ok, trees} = Helyx.Worktree.list(repo, hold: false)
    assert Enum.any?(trees, &(&1.branch == "helyx/retained"))

    assert %{"result" => %{"session" => id, "worktree" => %{"path" => root}}} =
             req(ann, "start", %{
               "cwd" => cwd,
               "model" => "fake/echo",
               "worktree" => %{"branch" => "ready"}
             })

    assert_directory(ann, core, id, Path.join(root, "nested"))
  end

  defp assert_directory(owner, core, id, cwd) do
    assert [%{id: ^id, cwd: ^cwd}] = Helyx.Sessions.list_live(core)

    assert %{"result" => %{"record" => %{"cwd" => ^cwd}}} =
             req(owner, "hub.records.get", %{"session" => id})
  end

  defp req(socket, op, params), do: Client.request(socket, "request", op, params)

  defp serve(context, limit) do
    core = :"coding_core_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: core, plugins: [Fake], sessions_dir: context.data},
      id: :coding_core
    )

    hub =
      start_supervised!(
        {Hub,
         core: core,
         default_owner: "owner",
         max_live_sessions: limit,
         server_token: fn -> @server_token end},
        id: :coding_hub
      )

    ws =
      start_supervised!(
        {WebSocket,
         core: core, port: 0, authority: Hub.authority(hub), extensions: [CodingAgent.WireOps]},
        id: :coding_ws
      )

    %{hub: hub, port: WebSocket.port(ws), core: core}
  end

  test "WireOps accepts git, worktree, file, and checkpoint ops", context do
    %{port: port} = serve(context, 10)
    socket = open_hub(port, nil)

    assert %{"ok" => true, "result" => %{"session" => wt_session, "worktree" => worktree}} =
             Client.request(socket, "1", "start", %{
               "cwd" => context.repo,
               "model" => "fake/echo",
               "worktree" => %{"branch" => "enabled"}
             })

    assert worktree["branch"] == "helyx/enabled"
    assert File.dir?(worktree["path"])

    assert %{"ok" => true, "result" => %{"worktrees" => worktrees}} =
             Client.request(socket, "2", "worktrees.list", %{"cwd" => context.repo})

    assert Enum.any?(worktrees, &(&1["branch"] == "helyx/enabled"))

    assert %{"ok" => true, "result" => %{"entries" => entries}} =
             Client.request(socket, "3", "files.tree", %{"cwd" => context.repo})

    assert Enum.any?(entries, &(&1["path"] == "a.txt"))

    assert %{"ok" => true, "result" => %{"content" => "edited\n"}} =
             Client.request(socket, "4", "files.read", %{"cwd" => context.repo, "path" => "a.txt"})

    assert %{"ok" => true, "result" => %{"files" => files}} =
             Client.request(socket, "5", "git.diff", %{"cwd" => context.repo})

    assert Enum.any?(files, &(&1["path"] == "a.txt"))

    assert %{"ok" => true, "result" => %{"sha" => sha}} =
             Client.request(socket, "6", "git.commit", %{
               "cwd" => context.repo,
               "message" => "commit enabled"
             })

    assert byte_size(sha) == 40

    {:ok, _} = Checkpoint.capture(worktree["path"], wt_session, "t1", hold: false)

    assert %{"ok" => true, "result" => %{"checkpoints" => [%{"turn_id" => "t1"}]}} =
             Client.request(socket, "7", "checkpoints.list", %{"session" => wt_session})

    assert %{"ok" => true} =
             Client.request(socket, "8", "worktrees.remove", %{
               "path" => worktree["path"],
               "force" => true
             })

    refute File.exists?(worktree["path"])
  end

  defp assert_coding_rejected(socket, session, context) do
    coding_requests = [
      {"git.diff", %{"cwd" => context.repo}},
      {"git.commit", %{"cwd" => context.repo, "message" => "nope"}},
      {"git.push", %{"cwd" => context.repo}},
      {"worktrees.list", %{"cwd" => context.repo}},
      {"worktrees.remove", %{"path" => context.existing_wt.path, "force" => true}},
      {"files.tree", %{"cwd" => context.repo}},
      {"files.read", %{"cwd" => context.repo, "path" => "a.txt"}},
      {"checkpoints.list", %{"session" => session}},
      {"checkpoints.diff", %{"session" => session, "from" => "t1"}},
      {"checkpoints.restore", %{"session" => session, "turn_id" => "t1"}}
    ]

    for {{op, params}, idx} <- Enum.with_index(coding_requests) do
      reply = Client.request(socket, "c-#{idx}", op, params)
      assert %{"ok" => false, "error" => %{"code" => "unknown_op"}} = reply, op
    end

    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             Client.request(socket, "wt-start", "start", %{
               "cwd" => context.repo,
               "model" => "fake/echo",
               "worktree" => %{"branch" => "blocked"}
             })
  end

  defp assert_zero_side_effects(context, core, expected_sessions) do
    assert git_head!(context.repo) == context.head
    assert File.read!(Path.join(context.repo, "a.txt")) == "edited-after-checkpoint\n"
    assert File.exists?(Path.join(context.repo, "untracked.txt"))
    assert File.dir?(context.existing_wt.path)

    {:ok, worktrees} = Worktree.list(context.repo, hold: false)
    refute Enum.any?(worktrees, &(&1.branch == "helyx/blocked"))
    assert length(Helyx.Sessions.list_live(core)) == expected_sessions
  end

  defp open_hub(port, token) do
    {:ok, socket} = Client.upgrade(port)
    nonce = Client.challenge(socket)

    hello =
      case token do
        nil -> Client.hello(nonce, @server_token)
        _ -> Map.put(Client.hello(nonce, token), "token", hd(String.split(token, ".")))
      end

    Client.send_frame(socket, hello)
    {:frame, %{"type" => "welcome"}} = Client.recv(socket)
    socket
  end

  defp git!(dir, args) do
    {_out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    :ok
  end

  defp git_head!(dir) do
    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: dir, stderr_to_stdout: true)
    String.trim(sha)
  end
end
