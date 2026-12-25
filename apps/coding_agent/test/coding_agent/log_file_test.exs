defmodule CodingAgent.LogFileTest do
  # The hold changes the log handlers of the VM, which every test shares,
  # so this module runs alone.
  use ExUnit.Case, async: false

  alias CodingAgent.LogFile

  require Logger

  @moduletag :tmp_dir
  @load_ms 10_000

  test "routes logs to rotating file, switches paths, and restores handlers on exit or raise",
       %{tmp_dir: dir} do
    {:ok, default} = :logger.get_handler_config(:default)
    path = Path.join(dir, "server.log")

    assert LogFile.run(path, fn held ->
             assert held == :ok

             assert {:ok, %{config: %{file: file, max_no_bytes: cap, max_no_files: 1}}} =
                      :logger.get_handler_config(:helyx_server_log)

             assert file == String.to_charlist(path)
             assert cap == LogFile.max_bytes()
             assert dropping?()
             Logger.error("log file marker")
             :result
           end) == :result

    assert :logger.get_handler_config(:default) == {:ok, default}
    assert removed?()
    assert File.read!(path) =~ "log file marker"

    # Logs emitted outside the run do not reach the file.
    ExUnit.CaptureLog.capture_log(fn -> Logger.error("after the hold") end)
    LogFile.run(path, fn :ok -> Logger.error("second hold") end)
    assert File.read!(path) =~ "second hold"
    refute File.read!(path) =~ "after the hold"

    # Switching to another path directs logs there.
    other = Path.join(dir, "other.log")
    LogFile.run(other, fn :ok -> Logger.error("to the other") end)
    assert File.read!(other) =~ "to the other"
    refute File.read!(other) =~ "second hold"

    assert_raise RuntimeError, fn -> LogFile.run(path, fn _ -> raise "x" end) end
    assert :logger.get_handler_config(:default) == {:ok, default}
    assert removed?()
  end

  test "handles killed holder, existing drop filter, and absent :default", %{tmp_dir: dir} do
    kill_holder(Path.join(dir, "killed.log"))
    second = Path.join(dir, "second.log")
    LogFile.run(second, fn :ok -> Logger.error("after kill") end)
    assert File.read!(second) =~ "after kill"
    refute dropping?()

    # Pre-existing drop filter left by an overload restart of :default.
    :ok = :logger.add_handler_filter(:default, :helyx_server_log, {&LogFile.drop/2, :held})
    on_exit(fn -> _ = :logger.remove_handler_filter(:default, :helyx_server_log) end)
    assert LogFile.run(Path.join(dir, "pre.log"), fn :ok -> dropping?() end)
    refute dropping?()

    # Runs cleanly when :default is absent.
    {:ok, default} = :logger.get_handler_config(:default)
    :ok = :logger.remove_handler(:default)
    on_exit(fn -> _ = :logger.add_handler(:default, default.module, default) end)

    path = Path.join(dir, "no_default.log")

    assert LogFile.run(path, fn :ok ->
             Logger.error("no default marker")
             :result
           end) == :result

    assert removed?()
    assert File.read!(path) =~ "[error] no default marker"
    assert :logger.get_handler_config(:default) == {:error, {:not_found, :default}}
  end

  test "rejects non-regular, unwritable, oversized, and control-char paths", %{tmp_dir: dir} do
    p = &Path.join(dir, &1)
    File.mkdir!(folder = p.("folder.log"))
    File.write!(ro_file = p.("ro.log"), "")
    File.chmod!(ro_file, 0o400)
    File.mkdir!(ro_dir = p.("ro_dir"))
    File.chmod!(ro_dir, 0o500)
    on_exit(fn -> File.chmod!(ro_dir, 0o700) end)
    ro_path = Path.join(ro_dir, "server.log")
    File.ln_s!(missing = p.("missing"), dangling = p.("dangling.log"))
    File.write!(real = p.("real"), "")
    File.ln_s!(real, linked = p.("linked.log"))
    {_, 0} = System.cmd("mkfifo", [fifo = p.("fifo.log")])

    for {label, path, expected} <- [
          {"folder", folder, "no log file for this run (is a folder): #{folder}"},
          {"unwritable file", ro_file, "(does not open: permission denied): #{ro_file}"},
          {"unwritable dir", ro_path, "(does not open: permission denied): "},
          {"dangling symlink", dangling, "(is a symbolic link): #{dangling}"},
          {"file symlink", linked, "(is a symbolic link): #{linked}"},
          {"fifo", fifo, "(is not a regular file): #{fifo}"},
          {"device", "/dev/null", "no log file for this run (is not a regular file): /dev/null"}
        ] do
      assert bad(path) =~ expected, label
    end

    refute File.exists?(missing)
    assert File.read!(real) == ""

    long_notice = bad(p.(String.duplicate("a", 5000)))
    assert long_notice =~ "no log file for this run (does not open: file name too long): "
    assert byte_size(long_notice) <= 4000

    File.mkdir!(ctrl = p.("bad\nname"))
    ctrl_notice = bad(ctrl)
    assert String.valid?(ctrl_notice)
    refute ctrl_notice =~ "\n"
  end

  defp bad(path) do
    {:ok, default} = :logger.get_handler_config(:default)

    task =
      Task.async(fn ->
        LogFile.run(path, fn held ->
          assert {:error, notice} = held
          assert removed?() and dropping?()
          notice
        end)
      end)

    notice = Task.await(task, @load_ms)
    assert :logger.get_handler_config(:default) == {:ok, default}
    notice
  end

  defp kill_holder(path) do
    test = self()

    holder =
      spawn(fn ->
        LogFile.run(path, fn :ok ->
          send(test, :holding)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :holding
    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, :killed}
  end

  defp removed?,
    do: :logger.get_handler_config(:helyx_server_log) == {:error, {:not_found, :helyx_server_log}}

  defp dropping? do
    {:ok, %{filters: filters}} = :logger.get_handler_config(:default)
    List.keymember?(filters, :helyx_server_log, 0)
  end
end
