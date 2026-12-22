defmodule CodingAgent.WebSocketWorktreeTest do
  # The worktree params of `start` and the `worktrees.*` ops
  # (`docs/features/worktree-sessions.md`). Not async: each test sets the
  # application env `:worktree_root`.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @moduletag :integration

  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "worktrees")
    previous = Application.get_env(:helyx_plugins, :worktree_root)
    Application.put_env(:helyx_plugins, :worktree_root, root)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:helyx_plugins, :worktree_root, previous),
        else: Application.delete_env(:helyx_plugins, :worktree_root)
    end)

    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake]})

    transport =
      start_supervised!({WebSocket, core: core, port: 0, extensions: [CodingAgent.WireOps]})

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init"])
    git!(repo, ["commit", "--allow-empty", "-m", "one"])

    %{core: core, repo: repo, socket: Client.open(WebSocket.port(transport))}
  end

  test "a start with a worktree runs the session there, and the worktree lists and removes",
       %{core: core, repo: repo, socket: socket} do
    params = %{"cwd" => repo, "model" => "fake/echo", "worktree" => %{"branch" => "wire"}}

    assert %{"ok" => true, "result" => %{"session" => id, "worktree" => worktree}} =
             Client.request(socket, "1", "start", params)

    assert %{"path" => path, "branch" => "helyx/wire"} = worktree
    assert [%{id: ^id, cwd: ^path}] = Helyx.Sessions.list_live(core)

    assert %{"ok" => true, "result" => %{"worktrees" => [main, listed]}} =
             Client.request(socket, "2", "worktrees.list", %{"cwd" => repo})

    assert main["path"] == repo

    assert %{"path" => ^path, "branch" => "helyx/wire", "dirty" => 0, "ahead" => nil} = listed

    File.write!(Path.join(path, "new"), "")

    assert %{"ok" => false, "error" => %{"code" => "dirty_worktree"}} =
             Client.request(socket, "3", "worktrees.remove", %{"path" => path})

    assert %{"ok" => true, "result" => %{}} =
             Client.request(socket, "4", "worktrees.remove", %{"path" => path, "force" => true})

    refute File.exists?(path)
  end

  test "a worktree branch that is taken answers start_failed with the reason",
       %{repo: repo, socket: socket} do
    git!(repo, ["branch", "helyx/taken"])
    params = %{"cwd" => repo, "model" => "fake/echo", "worktree" => %{"branch" => "taken"}}

    assert %{"ok" => false, "error" => %{"code" => "start_failed", "text" => text}} =
             Client.request(socket, "1", "start", params)

    assert text =~ "helyx/taken exists already"
  end

  test "git.diff shows a change, git.commit commits it, and git.push without origin fails",
       %{repo: repo, socket: socket} do
    git!(repo, ["config", "user.name", "t"])
    git!(repo, ["config", "user.email", "t@t"])
    File.write!(Path.join(repo, "a.txt"), "a\n")

    assert %{"ok" => true, "result" => %{"diff" => "", "truncated" => false, "files" => files}} =
             Client.request(socket, "1", "git.diff", %{"cwd" => repo})

    assert [%{"path" => "a.txt", "status" => "untracked", "added" => nil}] = files

    assert %{"ok" => true, "result" => %{"sha" => sha}} =
             Client.request(socket, "2", "git.commit", %{"cwd" => repo, "message" => "add a"})

    assert byte_size(sha) == 40

    assert %{"ok" => true, "result" => %{"files" => []}} =
             Client.request(socket, "3", "git.diff", %{"cwd" => repo})

    assert %{"ok" => false, "error" => %{"code" => "failed"}} =
             Client.request(socket, "4", "git.push", %{"cwd" => repo})
  end

  defp git!(dir, args) do
    {_out, 0} =
      System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    :ok
  end
end
