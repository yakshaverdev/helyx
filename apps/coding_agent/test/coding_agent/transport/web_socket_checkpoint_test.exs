defmodule CodingAgent.WebSocketCheckpointTest do
  # The `checkpoints.*` ops over the wire: the checkpoints of a session in
  # the git repository of its folder (`docs/features/wire-protocol.md`).
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag :integration

  alias CodingAgent.Checkpoint
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  test "list, diff, restore, and refuse invalid checkpoint requests", %{tmp_dir: dir} do
    data = Path.join(dir, "data")
    File.mkdir_p!(data)
    core = :"core_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake], sessions_dir: data})

    transport =
      start_supervised!({WebSocket, core: core, port: 0, extensions: [CodingAgent.WireOps]})

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "--quiet"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "--quiet", "-m", "one"])

    socket = Client.open(WebSocket.port(transport))
    %{"session" => id} = ok!(socket, "start", %{"cwd" => repo, "model" => "fake/echo"})
    assert ok!(socket, "checkpoints.list", %{"session" => id}) == %{"checkpoints" => []}

    {:ok, %{ref: ref1, sha: sha1}} = Checkpoint.capture(repo, id, "t1", hold: false)
    File.write!(Path.join(repo, "a.txt"), "two\n")
    File.write!(Path.join(repo, "new.txt"), "new\n")
    {:ok, %{ref: ref2}} = Checkpoint.capture(repo, id, "t2", hold: false)

    %{"checkpoints" => [second, first]} = ok!(socket, "checkpoints.list", %{"session" => id})
    assert %{"turn_id" => "t2", "ref" => ^ref2} = second
    assert %{"turn_id" => "t1", "ref" => ^ref1, "sha" => ^sha1, "created_at" => ms} = first
    assert is_integer(ms) and ms <= second["created_at"]

    by_id = %{"session" => id, "from" => "t1", "to" => "t2"}
    assert %{"diff" => diff, "truncated" => false} = ok!(socket, "checkpoints.diff", by_id)
    assert diff =~ "-one\n+two\n" and diff =~ "new.txt"

    by_ref = %{"session" => id, "from" => ref1, "to" => ref2}
    assert %{"diff" => ^diff} = ok!(socket, "checkpoints.diff", by_ref)

    File.write!(Path.join(repo, "a.txt"), "three\n")
    to_work = ok!(socket, "checkpoints.diff", %{"session" => id, "from" => "t2"})
    assert to_work["diff"] =~ "-two\n+three\n"

    assert ok!(socket, "checkpoints.restore", %{"session" => id, "turn_id" => "t1"}) ==
             %{"restored" => true, "turn_id" => "t1"}

    assert File.read!(Path.join(repo, "a.txt")) == "one\n"
    refute File.exists?(Path.join(repo, "new.txt"))

    other_from = %{"session" => id, "from" => "refs/helyx/checkpoints/#{id}x/t1"}
    other_to = %{"session" => id, "from" => "t1", "to" => "refs/helyx/checkpoints/o/t1"}
    missing = %{"session" => id, "turn_id" => "nope"}
    unknown = %{"session" => "AAAAAAAAAAAA"}

    for {label, op, params, code, snippet} <- [
          {"other from", "checkpoints.diff", other_from, "bad_params", ""},
          {"other to", "checkpoints.diff", other_to, "bad_params", ""},
          {"missing turn", "checkpoints.restore", missing, "failed", "does not exist"},
          {"missing session", "checkpoints.list", unknown, "session_not_found", ""}
        ] do
      reply = req(socket, op, params)
      assert {reply["ok"], reply["error"]["code"]} == {false, code}, label
      assert reply["error"]["text"] =~ snippet, label
    end
  end

  defp req(socket, op, params), do: Client.request(socket, "c", op, params)

  defp ok!(socket, op, params) do
    assert %{"ok" => true, "result" => result} = req(socket, op, params)
    result
  end

  defp git!(dir, args) do
    opts = [cd: dir, stderr_to_stdout: true]
    {_, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args], opts)
  end
end
