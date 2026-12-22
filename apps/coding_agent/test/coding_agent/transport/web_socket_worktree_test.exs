defmodule CodingAgent.WebSocketWorktreeTest do
  # The worktree params of `start`, `worktrees.*`, and `git.*` ops
  # (`docs/features/worktree-sessions.md`). Not async: sets `:worktree_root`.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir
  @moduletag :integration

  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  test "worktree start/list/remove, taken branch error, and git diff/commit/push",
       %{tmp_dir: dir} do
    previous = Application.get_env(:helyx_plugins, :worktree_root)
    Application.put_env(:helyx_plugins, :worktree_root, Path.join(dir, "worktrees"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:helyx_plugins, :worktree_root, previous),
        else: Application.delete_env(:helyx_plugins, :worktree_root)
    end)

    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], model: "fake/echo"})

    transport =
      start_supervised!({WebSocket, core: core, port: 0, extensions: [CodingAgent.WireOps]})

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init"])
    git!(repo, ["config", "user.name", "t"])
    git!(repo, ["config", "user.email", "t@t"])
    git!(repo, ["commit", "--allow-empty", "-m", "one"])

    socket = Client.open(WebSocket.port(transport))
    cwd = %{"cwd" => repo}
    # Omit "model" to prove worktree start inherits Core's default model.
    params = %{"cwd" => repo, "worktree" => %{"branch" => "wire"}}

    %{"session" => id, "worktree" => %{"path" => path, "branch" => "helyx/wire"}} =
      ok!(socket, "start", params)

    assert [%{id: ^id, cwd: ^path}] = Helyx.Sessions.list_live(core)

    %{"worktrees" => [main, listed]} = ok!(socket, "worktrees.list", cwd)
    assert main["path"] == repo
    assert %{"path" => ^path, "branch" => "helyx/wire", "dirty" => 0, "ahead" => nil} = listed

    File.write!(Path.join(path, "new"), "")
    assert error_code(req(socket, "worktrees.remove", %{"path" => path})) == "dirty_worktree"
    assert ok!(socket, "worktrees.remove", %{"path" => path, "force" => true}) == %{}
    refute File.exists?(path)

    git!(repo, ["branch", "helyx/taken"])
    reply = req(socket, "start", %{params | "worktree" => %{"branch" => "taken"}})
    assert error_code(reply) == "start_failed"
    assert reply["error"]["text"] =~ "helyx/taken exists already"

    File.write!(Path.join(repo, "a.txt"), "a\n")
    %{"diff" => "", "truncated" => false, "files" => files} = ok!(socket, "git.diff", cwd)
    assert [%{"path" => "a.txt", "status" => "untracked", "added" => nil}] = files

    %{"sha" => sha} = ok!(socket, "git.commit", %{"cwd" => repo, "message" => "add a"})
    assert byte_size(sha) == 40
    assert %{"files" => []} = ok!(socket, "git.diff", cwd)
    assert error_code(req(socket, "git.push", cwd)) == "failed"
  end

  defp req(socket, op, params), do: Client.request(socket, "w", op, params)

  defp ok!(socket, op, params) do
    assert %{"ok" => true, "result" => result} = req(socket, op, params)
    result
  end

  defp error_code(%{"ok" => false, "error" => %{"code" => code}}), do: code

  defp git!(dir, args) do
    opts = [cd: dir, stderr_to_stdout: true]
    {_, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args], opts)
  end
end
