defmodule CodingAgent.WireOpsTest do
  # Product-selected WebSocket operations: Git, worktree, file, and checkpoint
  # operations (and `start` worktree creation) are off by default and enabled
  # explicitly with `CodingAgent.WireOps`.
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag :tmp_dir

  alias CodingAgent.Checkpoint
  alias Helyx.{Hub, Worktree}
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket
  alias Helyx.Transport.WebSocket.{Extension, Ops}

  @server_token "the server token"

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:helyx_plugins, :worktree_root)
    Application.put_env(:helyx_plugins, :worktree_root, Path.join(dir, "worktrees"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:helyx_plugins, :worktree_root, previous),
        else: Application.delete_env(:helyx_plugins, :worktree_root)
    end)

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

    %{dir: dir, repo: repo, existing_wt: existing_wt, head: git_head!(repo)}
  end

  test "binding validates coding parameters" do
    {:ok, extensions} = Extension.index([CodingAgent.WireOps])
    assert CodingAgent.WireOps.id() == "coding"
    assert extensions.names == ["coding"]
    env = %{core: :none, extensions: extensions}

    bad_wt = %{"branch" => "a", "extra" => true}

    for {label, op, params} <- [
          {"bad git.diff scope", "git.diff", %{"cwd" => "/", "scope" => "invalid"}},
          {"extra worktree key", "start", %{"cwd" => "/", "worktree" => bad_wt}}
        ] do
      assert Ops.bind(env, op, params) == :bad_params, label
    end
  end

  test "default server rejects git, worktree, and checkpoint ops with zero side effects across absent and operator identities",
       context do
    # 1. Absent identity (loopback open server, no authority).
    %{core: open_core, port: open_port} = serve(context.dir, tag: :open, hub: false)
    assert_rejected_for(Client.open(open_port), context)
    assert_zero_side_effects(context, open_core, 1)

    # 2. Hub-backed default server: operator identity and bad token rejected at hello.
    %{core: hub_core, port: port} = serve(context.dir, tag: :hub)
    operator = open_hub(port)
    assert_rejected_for(operator, context)

    # Non-nil hello.token is refused by single-owner Hub with 4401.
    {:ok, refused} = Client.upgrade(port)
    hello = Map.put(Client.hello(Client.challenge(refused), @server_token), "token", "any-token")
    Client.send_frame(refused, hello)
    assert {:close, 4401} = Client.recv(refused)

    # Regular session ops still work; unknown op answers unknown_op without closing.
    reply = req(operator, "sessions.live", %{})
    assert {reply["ok"], length(reply["result"]["sessions"])} == {true, 1}
    assert error_code(req(operator, "not.an.op", %{})) == "unknown_op"
    assert_zero_side_effects(context, hub_core, 1)
  end

  test "a failed start retains its worktree and allows a subsequent subdirectory start",
       context do
    %{port: port, core: core} = serve(context.dir, extensions: [CodingAgent.WireOps])

    owner = open_hub(port)
    cwd = Path.join(context.repo, "nested")
    File.mkdir_p!(cwd)
    File.write!(Path.join(cwd, "file"), "content")
    git!(context.repo, ["add", "."])
    git!(context.repo, ["commit", "-m", "nested file"])

    bad = %{"cwd" => cwd, "model" => "missing/echo", "worktree" => %{"branch" => "retained"}}
    assert error_code(req(owner, "start", bad)) == "unknown_provider"

    {:ok, trees} = Worktree.list(context.repo, hold: false)
    assert Enum.any?(trees, &(&1.branch == "helyx/retained"))

    good = %{"cwd" => cwd, "model" => "fake/echo", "worktree" => %{"branch" => "ready"}}
    %{"session" => id, "worktree" => %{"path" => root}} = ok!(owner, "start", good)

    expected = Path.join(root, "nested")
    assert [%{id: ^id, cwd: ^expected}] = Helyx.Sessions.list_live(core)

    assert %{"record" => %{"cwd" => ^expected}} =
             ok!(owner, "hub.records.get", %{"session" => id})
  end

  test "WireOps accepts git, worktree, and checkpoint ops", %{dir: dir, repo: repo} do
    %{port: port} = serve(dir, extensions: [CodingAgent.WireOps])
    socket = open_hub(port)
    params = %{"cwd" => repo, "model" => "fake/echo", "worktree" => %{"branch" => "enabled"}}

    assert %{"session" => id, "worktree" => %{"path" => path, "branch" => "helyx/enabled"}} =
             ok!(socket, "start", params)

    for no_cwd <- [
          %{"model" => "fake/echo", "worktree" => %{"branch" => "no-cwd"}},
          %{"cwd" => nil, "model" => "fake/echo", "worktree" => %{"branch" => "null-cwd"}},
          %{"cwd" => "", "model" => "fake/echo", "worktree" => %{"branch" => "empty-cwd"}},
          %{"cwd" => "   ", "model" => "fake/echo", "worktree" => %{"branch" => "blank-cwd"}}
        ] do
      assert error_code(req(socket, "start", no_cwd)) == "start_failed"
    end

    %{"session" => nocwd_id} = ok!(socket, "start", %{"model" => "fake/echo"})
    assert %{"checkpoints" => []} = ok!(socket, "checkpoints.list", %{"session" => nocwd_id})

    assert error_code(req(socket, "checkpoints.diff", %{"session" => nocwd_id, "from" => "t1"})) ==
             "failed"

    assert error_code(
             req(socket, "checkpoints.restore", %{"session" => nocwd_id, "turn_id" => "t1"})
           ) == "failed"

    cwd = %{"cwd" => repo}
    assert File.dir?(path)
    %{"worktrees" => trees} = ok!(socket, "worktrees.list", cwd)
    assert Enum.any?(trees, &(&1["branch"] == "helyx/enabled"))

    %{"files" => files} = ok!(socket, "git.diff", cwd)
    assert Enum.any?(files, &(&1["path"] == "a.txt"))
    %{"sha" => sha} = ok!(socket, "git.commit", %{"cwd" => repo, "message" => "enabled"})
    assert byte_size(sha) == 40

    {:ok, _} = Checkpoint.capture(path, id, "t1", hold: false)
    %{"checkpoints" => cps} = ok!(socket, "checkpoints.list", %{"session" => id})
    assert [%{"turn_id" => "t1"}] = cps

    assert %{} = ok!(socket, "worktrees.remove", %{"path" => path, "force" => true})
    refute File.exists?(path)
  end

  defp serve(dir, opts) do
    tag = Keyword.get(opts, :tag, :coding)
    data = Path.join(dir, "#{tag}_data")
    File.mkdir_p!(data)
    File.chmod!(data, 0o700)

    core = :"#{tag}_core_#{System.unique_integer([:positive])}"
    core_spec = {Helyx.Core, name: core, plugins: [Fake], sessions_dir: data}
    start_supervised!(core_spec, id: {tag, :core})

    hub =
      if Keyword.get(opts, :hub, true) do
        base = [core: core, server_token: fn -> @server_token end]
        start_supervised!({Hub, base}, id: {tag, :hub})
      end

    auth = if hub, do: [authority: Hub.authority(hub)], else: []
    ws_opts = [core: core, port: 0] ++ auth ++ Keyword.take(opts, [:extensions])
    ws = start_supervised!({WebSocket, ws_opts}, id: {tag, :ws})
    %{core: core, hub: hub, port: WebSocket.port(ws)}
  end

  defp assert_rejected_for(socket, %{repo: repo} = context) do
    %{"session" => session} = ok!(socket, "start", %{"cwd" => repo, "model" => "fake/echo"})
    {:ok, _} = Checkpoint.capture(repo, session, "t1", hold: false)
    File.write!(Path.join(repo, "a.txt"), "edited-after-checkpoint\n")
    assert_coding_rejected(socket, session, context)
  end

  defp assert_coding_rejected(socket, session, %{repo: repo, existing_wt: existing_wt}) do
    cwd = %{"cwd" => repo}

    for {op, params} <- [
          {"git.diff", cwd},
          {"git.commit", %{"cwd" => repo, "message" => "nope"}},
          {"git.push", cwd},
          {"worktrees.list", cwd},
          {"worktrees.remove", %{"path" => existing_wt.path, "force" => true}},
          {"checkpoints.list", %{"session" => session}},
          {"checkpoints.diff", %{"session" => session, "from" => "t1"}},
          {"checkpoints.restore", %{"session" => session, "turn_id" => "t1"}}
        ] do
      assert error_code(req(socket, op, params)) == "unknown_op", op
    end

    wt_start = %{"cwd" => repo, "model" => "fake/echo", "worktree" => %{"branch" => "blocked"}}
    assert error_code(req(socket, "start", wt_start)) == "bad_params"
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

  defp req(socket, op, params), do: Client.request(socket, "req", op, params)

  defp ok!(socket, op, params) do
    assert %{"ok" => true, "result" => result} = req(socket, op, params)
    result
  end

  defp error_code(%{"ok" => false, "error" => %{"code" => code}}), do: code

  defp open_hub(port), do: Client.open(port, @server_token)

  defp git!(dir, args) do
    opts = [cd: dir, stderr_to_stdout: true]
    {_, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args], opts)
  end

  defp git_head!(dir) do
    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: dir, stderr_to_stdout: true)
    String.trim(sha)
  end
end
