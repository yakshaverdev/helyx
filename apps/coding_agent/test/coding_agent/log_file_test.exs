defmodule CodingAgent.LogFileTest do
  # The hold changes the log handlers of the VM, which every test shares,
  # and one process holds at a time, so this module runs alone.
  use ExUnit.Case, async: false

  alias CodingAgent.LogFile

  require Logger

  @moduletag :tmp_dir
  @load_ms 10_000

  test "holds logs to file, switches paths, and restores handlers", %{tmp_dir: dir} do
    {:ok, default} = :logger.get_handler_config(:default)
    path = Path.join(dir, "tui.log")

    assert LogFile.run(path, fn held ->
             assert held == :ok
             assert {:ok, %{config: %{file: file}}} = :logger.get_handler_config(:helyx_tui_log)
             assert file == String.to_charlist(path)
             assert dropping?() and not closed?()
             Logger.error("log file marker")
             :result
           end) == :result

    assert :logger.get_handler_config(:default) == {:ok, default}
    assert closed?()
    assert File.read!(path) =~ "log file marker"

    # Reuses closed handler on next hold without capturing logs emitted between holds.
    ExUnit.CaptureLog.capture_log(fn -> Logger.error("after the hold") end)
    LogFile.run(path, fn :ok -> Logger.error("second hold") end)
    sync()
    assert File.read!(path) =~ "second hold"
    refute File.read!(path) =~ "after the hold"

    # Switching to another path directs logs there.
    other = Path.join(dir, "other.log")
    LogFile.run(other, fn :ok -> Logger.error("to the other") end)
    sync()
    assert File.read!(other) =~ "to the other"
    refute File.read!(other) =~ "second hold"

    assert_raise RuntimeError, fn -> LogFile.run(path, fn _ -> raise "x" end) end
    assert :logger.get_handler_config(:default) == {:ok, default}
    assert closed?()
  end

  test "handles killed holder, existing drop filter, and non-std :default", %{tmp_dir: dir} do
    kill_holder(Path.join(dir, "killed.log"))
    second = Path.join(dir, "second.log")
    LogFile.run(second, fn :ok -> Logger.error("after kill") end)
    sync()
    assert File.read!(second) =~ "after kill"
    refute dropping?()

    # Pre-existing drop filter left by an overload restart of :default.
    :ok = :logger.add_handler_filter(:default, :helyx_tui_log, {&LogFile.drop/2, :held})
    on_exit(fn -> _ = :logger.remove_handler_filter(:default, :helyx_tui_log) end)
    assert LogFile.run(Path.join(dir, "pre.log"), fn :ok -> dropping?() end)
    refute dropping?()

    # Non-std :default handler has no filesync process to drain.
    {:ok, default} = :logger.get_handler_config(:default)
    :ok = :logger.remove_handler(:default)

    try do
      :ok = :logger.add_handler(:default, :logger_disk_log_h, %{config: %{file: ~c"#{dir}/disk"}})
      assert LogFile.run(Path.join(dir, "disk.log"), fn :ok -> :ran end) == :ran
    after
      _ = :logger.remove_handler(:default)
      :ok = :logger.add_handler(:default, default.module, default)
    end
  end

  test "handles runs when :default is absent and when it returns", %{tmp_dir: dir} do
    {:ok, default} = :logger.get_handler_config(:default)
    :ok = :logger.remove_handler(:default)
    on_exit(fn -> _ = :logger.add_handler(:default, default.module, default) end)

    path = Path.join(dir, "tui.log")

    assert LogFile.run(path, fn held ->
             assert held == :ok and not closed?()
             Logger.error("no default marker")
             :result
           end) == :result

    assert closed?()
    assert File.read!(path) =~ "[error] no default marker"
    assert :logger.get_handler_config(:default) == {:error, {:not_found, :default}}
    assert_raise RuntimeError, fn -> LogFile.run(path, fn :ok -> raise "x" end) end
    assert closed?()

    folder = Path.join(dir, "dir.log")
    File.mkdir!(folder)
    assert {:error, notice} = LogFile.run(folder, & &1)
    assert notice =~ "(is a folder)"

    kill_holder(Path.join(dir, "first.log"))
    still_off = Path.join(dir, "still_off.log")
    assert :ok = LogFile.run(still_off, fn :ok -> Logger.error("after kill no default") end)
    assert File.read!(still_off) =~ "[error] after kill no default"

    :ok = :logger.add_handler(:default, default.module, default)
    assert LogFile.run(Path.join(dir, "second.log"), fn :ok -> dropping?() end)
    refute dropping?()
  end

  test "rejects non-regular, unwritable, oversized, and control-char paths", %{tmp_dir: dir} do
    p = &Path.join(dir, &1)
    File.mkdir!(folder = p.("folder.log"))
    File.write!(ro_file = p.("ro.log"), "")
    File.chmod!(ro_file, 0o400)
    File.mkdir!(ro_dir = p.("ro_dir"))
    File.chmod!(ro_dir, 0o500)
    on_exit(fn -> File.chmod!(ro_dir, 0o700) end)
    ro_path = Path.join(ro_dir, "tui.log")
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

  # The process of `:default` ends while the hold waits for it.
  @tag :slow
  test "a terminal handler that ends during the drain", %{tmp_dir: dir} do
    log = inspect(Path.join(dir, "tui.log"))

    out =
      run_child_vm(dir, "drain.exs", """
      handler = Process.whereis(:logger_std_h_default)
      main = self()

      spawn(fn ->
        :erlang.suspend_process(handler)
        send(main, :suspended)

        wait = fn wait ->
          case Process.info(handler, :message_queue_len) do
            {:message_queue_len, 0} -> Process.sleep(5); wait.(wait)
            _queued -> Process.exit(handler, :kill)
          end
        end

        wait.(wait)
      end)

      receive do: (:suspended -> :ok)
      result = CodingAgent.LogFile.run(#{log}, fn :ok -> :ran end)
      IO.puts("RESULT \#{inspect(result)}")
      """)

    assert out =~ "RESULT :ran"
  end

  # Lines queued on `:default` before the hold reach the terminal before `fun` starts.
  @tag :slow
  test "the queue of the terminal handler is written before fun starts", %{tmp_dir: dir} do
    log = inspect(Path.join(dir, "tui.log"))

    out =
      run_child_vm(dir, "queue.exs", """
      require Logger
      cfg = %{sync_mode_qlen: 1, drop_mode_qlen: 2}
      :ok = :logger.update_handler_config(:default, :config, cfg)
      handler = Process.whereis(:logger_std_h_default)
      main = self()

      helper =
        spawn(fn ->
          :erlang.suspend_process(handler)
          send(main, :suspended)
          receive do: (:go -> Process.sleep(200))
          :erlang.resume_process(handler)
        end)

      receive do: (:suspended -> :ok)
      for n <- 1..5, do: Logger.error("queued \#{n}")
      send(helper, :go)
      CodingAgent.LogFile.run(#{log}, fn :ok -> IO.puts("FUN STARTED") end)
      """)

    [before, _after] = String.split(out, "FUN STARTED")
    assert before =~ "queued 1"
    assert before =~ "switched from"
  end

  # The file handler process dies during the hold; `run/2` still returns the result of `fun`.
  @tag :slow
  test "a file handler that ends during the hold", %{tmp_dir: dir} do
    log = inspect(Path.join(dir, "tui.log"))

    out =
      run_child_vm(dir, "close.exs", """
      result =
        CodingAgent.LogFile.run(#{log}, fn :ok ->
          handler = Process.whereis(:logger_std_h_helyx_tui_log)
          ref = Process.monitor(handler)
          Process.exit(handler, :kill)
          receive do: ({:DOWN, ^ref, _, _, _} -> :ran)
        end)

      IO.puts("RESULT \#{inspect(result)}")
      """)

    assert out =~ "RESULT :ran"
  end

  # Concurrent loggers during 300 hold transitions must never leak an in-hold line to stderr.
  @tag :slow
  test "a process that logs during the change prints no line of a hold on stderr",
       %{tmp_dir: dir} do
    log = inspect(Path.join(dir, "tui.log"))

    out =
      run_child_vm(dir, "swap.exs", """
      require Logger
      count = :atomics.new(1, [])
      hidden = :ets.new(:hidden, [:public, :bag])

      tick = fn tick, seq ->
        before = :atomics.get(count, 1)
        Logger.error("tick " <> Integer.to_string(seq))
        Process.sleep(1)
        if before == :atomics.get(count, 1) and rem(before, 2) == 1,
          do: :ets.insert(hidden, {seq})
        tick.(tick, seq + 2)
      end

      loggers = for first <- [1, 2], do: spawn(fn -> tick.(tick, first) end)

      for _ <- 1..300 do
        CodingAgent.LogFile.run(#{log}, fn :ok ->
          :atomics.add(count, 1, 1)
          Process.sleep(10)
          :atomics.add(count, 1, 1)
        end)
      end

      Enum.each(loggers, &Process.exit(&1, :kill))
      :logger_std_h.filesync(:default)
      seqs = for {seq} <- :ets.tab2list(hidden), do: Integer.to_string(seq)
      IO.puts("HIDDEN " <> Enum.join(seqs, ","))
      """)

    [_, hidden] = Regex.run(~r/^HIDDEN (.*)$/m, out)
    hidden = hidden |> String.split(",", trim: true) |> MapSet.new()
    lines = out |> String.split("\n", trim: true) |> Enum.reject(&(&1 =~ ~r/^HIDDEN /))
    assert MapSet.size(hidden) > 0

    for line <- lines do
      assert [_, seq] = Regex.run(~r/\[error\] tick (\d+)$/, line)
      refute MapSet.member?(hidden, seq)
    end
  end

  defp run_child_vm(dir, name, code) do
    script = Path.join(dir, name)
    File.write!(script, code)
    ebin = Application.app_dir(:coding_agent, "ebin")

    {out, 0} =
      System.cmd(System.find_executable("elixir"), ["-pa", ebin, script], stderr_to_stdout: true)

    out
  end

  defp bad(path) do
    {:ok, default} = :logger.get_handler_config(:default)

    task =
      Task.async(fn ->
        LogFile.run(path, fn held ->
          assert {:error, notice} = held
          assert closed?() and dropping?()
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

  defp sync, do: :ok = :logger_std_h.filesync(:helyx_tui_log)

  defp closed? do
    case :logger.get_handler_config(:helyx_tui_log) do
      {:ok, %{filters: filters}} -> List.keymember?(filters, :helyx_tui_log, 0)
      {:error, {:not_found, _}} -> true
    end
  end

  defp dropping? do
    {:ok, %{filters: filters}} = :logger.get_handler_config(:default)
    List.keymember?(filters, :helyx_tui_log, 0)
  end
end
