defmodule CodingAgent.LockTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Lock

  @moduletag :tmp_dir

  test "takes, prevents concurrent acquisition, writes and removes files, and releases", %{
    tmp_dir: dir
  } do
    base = Path.join(dir, "server")
    file = Path.join(dir, "server.json")

    assert {:ok, lock} = Lock.take(base)
    assert {:error, :locked} = Lock.take(base)

    assert :ok = Lock.write_file(lock, file, fn -> ~s({"ok":true}) end)
    assert File.read!(file) == ~s({"ok":true})
    assert File.stat!(file).mode |> Bitwise.band(0o777) == 0o600

    assert :ok = Lock.remove_file(lock, file)
    refute File.exists?(file)
    assert :ok = Lock.remove_file(lock, file)

    assert :ok = Lock.release(lock)
    assert {:ok, second} = Lock.take(base)
    assert :ok = Lock.release(second)
  end
end
