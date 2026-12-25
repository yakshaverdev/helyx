defmodule CodingAgent.LockTest do
  use ExUnit.Case, async: true

  alias CodingAgent.Lock

  @moduletag :tmp_dir

  test "takes, prevents concurrent acquisition, writes and removes files, and releases", %{
    tmp_dir: dir
  } do
    assert Lock.check() == :ok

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

  test "reports missing, inaccessible, exiting, symlink, and non-regular lock failures cleanly",
       %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    base = Path.join(dir, "server")

    assert {:error, {:lock_failed, _}} = Lock.take(base, lock_exe: nil)

    # An inaccessible helper (0641: other-execute set, owner-execute cleared) fails cleanly.
    no_exec = Path.join(dir, "no-exec-lock")
    File.write!(no_exec, "#!/bin/sh\nexit 0\n")
    File.chmod!(no_exec, 0o641)
    assert {:error, {:lock_failed, msg}} = Lock.take(base, lock_exe: no_exec)
    assert msg =~ "could not start lock helper:"

    broken = Path.join(dir, "broken-lock")
    File.write!(broken, "#!/bin/sh\nexit 0\n")
    File.chmod!(broken, 0o755)

    assert {:error, {:lock_failed, broken_msg}} = Lock.take(base, lock_exe: broken)
    assert is_binary(broken_msg) and broken_msg != ""

    # A symlink at the lock path is refused (O_NOFOLLOW) rather than following to another file.
    target = Path.join(dir, "target.json")
    File.write!(target, "{}")
    sym_base = Path.join(dir, "symlinked")
    File.ln_s!(target, sym_base <> ".lock")
    assert {:error, {:lock_failed, sym_msg}} = Lock.take(sym_base)
    assert sym_msg =~ "cannot open the lock file:"

    # A directory at the lock path fails with a clean lock error.
    dir_lock = Path.join(dir, "dirlock")
    File.mkdir_p!(dir_lock <> ".lock")
    assert {:error, {:lock_failed, dir_msg}} = Lock.take(dir_lock)
    assert dir_msg =~ "cannot open the lock file:"
  end
end
