defmodule CodingAgent.WebSocketCheckpointTest do
  # The `checkpoints.*` ops over the wire: the checkpoints of a session in
  # the git repository of its folder (`docs/features/wire-protocol.md`).
  use ExUnit.Case, async: true

  @moduletag :tmp_dir
  @moduletag :integration

  alias Helyx.Checkpoint
  alias Helyx.Provider.Fake
  alias Helyx.Test.WireClient, as: Client
  alias Helyx.Transport.WebSocket

  setup %{tmp_dir: dir} do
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

    assert %{"ok" => true, "result" => %{"session" => session}} =
             Client.request(socket, "start", "start", %{"cwd" => repo, "model" => "fake/echo"})

    %{repo: repo, socket: socket, session: session}
  end

  test "list, diff, and restore the checkpoints of a session",
       %{repo: repo, socket: socket, session: session} do
    assert %{"ok" => true, "result" => %{"checkpoints" => []}} =
             Client.request(socket, "1", "checkpoints.list", %{"session" => session})

    {:ok, %{ref: ref1, sha: sha1}} = Checkpoint.capture(repo, session, "t1", hold: false)
    File.write!(Path.join(repo, "a.txt"), "two\n")
    File.write!(Path.join(repo, "new.txt"), "new\n")
    {:ok, %{ref: ref2}} = Checkpoint.capture(repo, session, "t2", hold: false)

    assert %{"ok" => true, "result" => %{"checkpoints" => [second, first]}} =
             Client.request(socket, "2", "checkpoints.list", %{"session" => session})

    assert %{"turn_id" => "t2", "ref" => ^ref2} = second
    assert %{"turn_id" => "t1", "ref" => ^ref1, "sha" => ^sha1, "created_at" => ms} = first
    assert is_integer(ms) and ms <= second["created_at"]

    by_id = %{"session" => session, "from" => "t1", "to" => "t2"}

    assert %{"ok" => true, "result" => %{"diff" => diff, "truncated" => false}} =
             Client.request(socket, "3", "checkpoints.diff", by_id)

    assert diff =~ "-one\n+two\n"
    assert diff =~ "new.txt"

    by_ref = %{"session" => session, "from" => ref1, "to" => ref2}

    assert %{"ok" => true, "result" => %{"diff" => ^diff}} =
             Client.request(socket, "4", "checkpoints.diff", by_ref)

    File.write!(Path.join(repo, "a.txt"), "three\n")

    assert %{"ok" => true, "result" => %{"diff" => to_work}} =
             Client.request(socket, "5", "checkpoints.diff", %{
               "session" => session,
               "from" => "t2"
             })

    assert to_work =~ "-two\n+three\n"

    assert %{"ok" => true, "result" => %{"restored" => true, "turn_id" => "t1"}} =
             Client.request(socket, "6", "checkpoints.restore", %{
               "session" => session,
               "turn_id" => "t1"
             })

    assert File.read!(Path.join(repo, "a.txt")) == "one\n"
    refute File.exists?(Path.join(repo, "new.txt"))
  end

  test "a ref of another session is bad_params; a missing checkpoint or session is refused",
       %{socket: socket, session: session} do
    other = %{"session" => session, "from" => "refs/helyx/checkpoints/#{session}x/t1"}

    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             Client.request(socket, "1", "checkpoints.diff", other)

    to_other = %{"session" => session, "from" => "t1", "to" => "refs/helyx/checkpoints/o/t1"}

    assert %{"ok" => false, "error" => %{"code" => "bad_params"}} =
             Client.request(socket, "2", "checkpoints.diff", to_other)

    assert %{"ok" => false, "error" => %{"code" => "failed", "text" => text}} =
             Client.request(socket, "3", "checkpoints.restore", %{
               "session" => session,
               "turn_id" => "nope"
             })

    assert text =~ "does not exist"

    assert %{"ok" => false, "error" => %{"code" => "session_not_found"}} =
             Client.request(socket, "4", "checkpoints.list", %{"session" => "AAAAAAAAAAAA"})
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
