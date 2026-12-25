defmodule CodingAgent.PrintSignalTest do
  # Each test runs print mode in its own OS process with real pipes and signals.
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [wait_until: 3]

  alias CodingAgent.{Attach, Print}

  @moduletag :slow
  @moduletag :tmp_dir

  @load_ms 5_000
  @load_boot_ms 20_000

  @script ~S"""
  dir=$1; mode=$2; shift 2
  case $mode in
    stdout) { cat /dev/zero & "$@" </dev/null 2>"$dir/err"; echo $? >"$dir/status"; kill $!; } | sleep 20 ;;
    stderr) { cat /dev/zero >&2 & "$@" </dev/null; echo $? >"$dir/status"; kill $!; } 2>&1 >/dev/null | sleep 20 ;;
    stdin) sleep 20 | { "$@" >/dev/null 2>&1; echo $? >"$dir/status"; } ;;
    bad_stdin) { cat /dev/zero >&2 & printf '\377' | "$@"; echo $? >"$dir/status"; kill $!; } 2>&1 >/dev/null | sleep 20 ;;
    dir_stdin) "$@" <"$dir" >"$dir/out" 2>"$dir/err"; echo $? >"$dir/status" ;;
    closed_stderr) { printf '\377' | "$@" >"$dir/out"; echo $? >"$dir/status"; } 2>&1 | true ;;
    plain) "$@" </dev/null >"$dir/out" 2>"$dir/err"; echo $? >"$dir/status" ;;
  esac
  """

  @run ~S|System.halt(CodingAgent.CLI.main(["-p", "x", "--model", "fake/echo", dir]))|
  @log_prefix ~S"""
  spawn(fn -> Enum.each(1..100, fn _ -> :logger.warning(~c"queued") end) end)
  Process.sleep(200)
  """
  @halt ~S"""
  halt = fn status ->
    File.write!(Path.join(dir, "halted"), Integer.to_string(status))
    :erlang.halt(status, flush: false)
  end
  """

  for {label, mode, signal, status, code, wait_answer?} <- [
        {"stdout blocked", "stdout", "TERM", "143", @run, true},
        {"stderr blocked", "stderr", "TERM", "143", @run, false},
        {"stdin blocked", "stdin", "TERM", "143", @run, false},
        {"stdin blocked", "stdin", "HUP", "129", @run, false},
        {"log output and stdout blocked", "stdout", "TERM", "143", @log_prefix <> @run, false},
        {"error line blocked on stderr", "bad_stdin", "TERM", "143", @run, false}
      ] do
    test "SIG#{signal} with #{label} ends with #{status}", %{tmp_dir: dir} do
      pid = start(dir, unquote(mode), unquote(code))
      maybe_await_answer(dir, unquote(wait_answer?))
      kill!(pid, unquote(signal))

      assert await_file(Path.join(dir, "status"), Print.abort_ms() + @load_ms) ==
               unquote(status) <> "\n"
    end
  end

  test "SIGHUP during a waiting SIGTERM stop keeps 143", %{tmp_dir: dir} do
    run = ~S"""
    halt = fn s -> Process.sleep(CodingAgent.Print.abort_ms()); :erlang.halt(s, flush: false) end
    CodingAgent.Print.main(fn -> Process.sleep(2_000) && 0 end, halt)
    """

    pid = start(dir, "stdin", run)
    kill!(pid, "TERM")
    Process.sleep(2_000)
    kill!(pid, "HUP")
    assert await_file(Path.join(dir, "status"), Print.abort_ms() + @load_ms) == "143\n"
  end

  test "SIGQUIT keeps the OTP default and halts at once", %{tmp_dir: dir} do
    run = ~S[CodingAgent.Print.main(fn -> Process.sleep(60_000) && 0 end, halt)]
    pid = start(dir, "stdin", @halt <> run)
    kill!(pid, "QUIT")
    assert await_file(Path.join(dir, "status"), @load_ms) == "0\n"
    refute File.exists?(Path.join(dir, "halted"))
  end

  @closed_stderr ~S"""
  System.halt(CodingAgent.CLI.main(["-p", "x", "--model", "fake/echo", dir], halt))
  """
  @linked_crash ~S"""
  CodingAgent.Print.main(
    fn -> spawn_link(fn -> exit(:boom) end) && Process.sleep(:infinity) end,
    halt
  )
  """

  for {label, mode, body} <- [
        {"closed stderr pipe", "closed_stderr", @closed_stderr},
        {"linked process crash", "plain", @linked_crash}
      ] do
    test "#{label} ends with halt and 1", %{tmp_dir: dir} do
      launch(dir, unquote(mode), @halt <> unquote(body))
      assert await_file(Path.join(dir, "status"), run_ms()) == "1\n"
      assert File.read!(Path.join(dir, "halted")) == "1"
      assert File.read!(Path.join(dir, "out")) == ""
    end
  end

  test "stdin that is a folder ends with one error line and 1", %{tmp_dir: dir} do
    launch(dir, "dir_stdin", @run)
    assert await_file(Path.join(dir, "status"), run_ms()) == "1\n"
    assert File.read!(Path.join(dir, "out")) == ""
    err = File.read!(Path.join(dir, "err"))
    assert [_line] = Regex.scan(~r/^helyx: .*$/m, err)
    refute err =~ "print.ex"
  end

  defp kill!(pid, signal) do
    {_, 0} = System.cmd("kill", ["-#{signal}", pid])
  end

  defp start(dir, mode, run) do
    launch(dir, mode, run)
    pid = await_file(Path.join(dir, "pid"), @load_boot_ms)
    Process.sleep(1_000)
    pid
  end

  defp launch(dir, mode, run) do
    paths = Enum.flat_map(:code.get_path() -- [~c"."], &["-pa", List.to_string(&1)])
    pid_file = Path.join(dir, "pid")

    code = """
    spawn(fn ->
      ready? = fn -> CodingAgent.Print.Signal in :gen_event.which_handlers(:erl_signal_server) end
      Stream.repeatedly(fn -> ready?.() or Process.sleep(10) end) |> Enum.find(&(&1 == true))
      File.write!(#{inspect(pid_file)}, System.pid())
    end)

    dir = #{inspect(dir)}
    #{run}
    """

    args = ["-c", @script, "sh", dir, mode, System.find_executable("elixir")] ++ paths
    args = args ++ ["-e", code]

    Port.open({:spawn_executable, System.find_executable("sh")}, [
      :binary,
      :nouse_stdio,
      args: args,
      env: [{~c"HOME", String.to_charlist(dir)}]
    ])
  end

  defp run_ms, do: Attach.start_ms() + @load_boot_ms

  defp maybe_await_answer(dir, true), do: await_answer(dir)
  defp maybe_await_answer(_dir, false), do: :ok

  defp await_answer(dir) do
    sessions_dir = Path.join(dir, ".helyx/sessions")

    answered = fn ->
      case Helyx.Store.with_db(sessions_dir, &Helyx.Store.list_entries/1) do
        {:ok, {:ok, rows}} ->
          Enum.any?(rows, &(&1.type == "message" and &1.payload["role"] == "assistant"))

        _ ->
          false
      end
    end

    await(run_ms(), fn -> answered.() or File.exists?(Path.join(dir, "status")) end)
    unless answered.(), do: flunk("the run ended before the answer:" <> run_error(dir))
  end

  defp run_error(dir) do
    case File.read(Path.join(dir, "err")) do
      {:ok, text} when text != "" -> "\n" <> text
      _ -> ""
    end
  end

  defp await_file(path, ms) do
    await(ms, fn -> File.exists?(path) and File.read!(path) != "" end)
    File.read!(path)
  end

  defp await(ms, fun), do: wait_until(fun, ms, "the condition did not hold in time")
end
