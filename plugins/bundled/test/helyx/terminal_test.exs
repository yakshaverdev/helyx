defmodule Helyx.TerminalTest do
  use ExUnit.Case, async: true

  import Helyx.Test.OSHelpers

  alias Helyx.Terminal

  @moduletag :tmp_dir

  defp start(tmp_dir, opts \\ []) do
    {:ok, terminal} = Terminal.start_link([cwd: tmp_dir, shell: "/bin/sh"] ++ opts)
    :ok = Terminal.subscribe(terminal)
    terminal
  end

  # Collects output until `regex` matches it, and returns the captures.
  defp await(terminal, regex, acc \\ "") do
    case Regex.run(regex, acc) do
      nil ->
        receive do
          {:terminal_output, ^terminal, chunk} -> await(terminal, regex, acc <> chunk)
        after
          Helyx.Test.Events.wait_ms() -> flunk("no #{inspect(regex)}; got #{inspect(acc)}")
        end

      captures ->
        captures
    end
  end

  defp shell_pid(terminal) do
    :ok = Terminal.write(terminal, "echo PID=$$\n")
    [_, pid] = await(terminal, ~r/PID=(\d+)/)
    pid
  end

  test "runs the shell in cwd and sends its output to subscribers and the snapshot", %{
    tmp_dir: tmp_dir
  } do
    File.write!(Path.join(tmp_dir, "marker-file"), "")
    terminal = start(tmp_dir)

    :ok = Terminal.write(terminal, "ls; echo hel''lo\n")
    await(terminal, ~r/hello/)
    assert Terminal.snapshot(terminal) =~ "marker-file"
    assert Terminal.snapshot(terminal) =~ "hello"

    :ok = Terminal.write(terminal, "exit 3\n")
    assert_receive {:terminal_exit, ^terminal, 3}, Helyx.Test.Events.wait_ms()
  end

  test "resize sets the pty size", %{tmp_dir: tmp_dir} do
    terminal = start(tmp_dir, cols: 100, rows: 30)

    :ok = Terminal.write(terminal, "stty size\n")
    await(terminal, ~r/30 100/)

    :ok = Terminal.resize(terminal, 80, 24)
    :ok = Terminal.write(terminal, "stty size\n")
    await(terminal, ~r/24 80/)

    :ok = Terminal.resize(terminal, 9_999, 0)
    :ok = Terminal.write(terminal, "stty size\n")
    await(terminal, ~r/1 500/)
  end

  test "the scrollback keeps the newest output within the byte and line caps", %{
    tmp_dir: tmp_dir
  } do
    terminal = start(tmp_dir, max_bytes: 4096)
    :ok = Terminal.write(terminal, "seq 1 20000; echo do''ne\n")
    await(terminal, ~r/done/)
    snapshot = Terminal.snapshot(terminal)
    assert byte_size(snapshot) <= 4096
    assert snapshot =~ "20000"
    refute snapshot =~ "\n1\r\n"

    terminal = start(tmp_dir, max_lines: 10)
    :ok = Terminal.write(terminal, "seq 1 2000; echo do''ne\n")
    await(terminal, ~r/done/)
    snapshot = Terminal.snapshot(terminal)
    assert snapshot |> String.split("\n") |> length() <= 11
    assert snapshot =~ "2000"
  end

  test "close also ends background job groups", %{tmp_dir: dir} do
    terminal = start(dir)
    :ok = Terminal.write(terminal, "sh -c 'trap \"\" HUP TERM; echo BG=$$; exec sleep 60' &\n")
    [_, job] = await(terminal, ~r/BG=(\d+)/)
    assert :ok = Terminal.close(terminal)
    assert gone_within?(job)
  end

  test "close ends the shell and its process group", %{tmp_dir: tmp_dir} do
    terminal = start(tmp_dir)
    pid = shell_pid(terminal)
    # The foreground job ignores HUP and TERM, so only the KILL after the grace ends it.
    :ok = Terminal.write(terminal, "trap '' HUP TERM; sh -c 'echo JOB=$$; exec sleep 60'\n")
    [_, job] = await(terminal, ~r/JOB=(\d+)/)

    down = Process.monitor(terminal)
    assert :ok = Terminal.close(terminal)
    refute os_alive?(pid)
    assert gone_within?(job)
    assert_received {:terminal_exit, ^terminal, -9}
    assert_receive {:DOWN, ^down, :process, _, :normal}
    assert :ok = Terminal.close(terminal)
  end

  test "a dead subscriber is dropped, and a killed terminal releases its shell", %{
    tmp_dir: tmp_dir
  } do
    terminal = start(tmp_dir)
    pid = shell_pid(terminal)

    test = self()

    subscriber =
      spawn(fn ->
        :ok = Terminal.subscribe(terminal)
        send(test, :subscribed)
        Process.sleep(:infinity)
      end)

    assert_receive :subscribed
    wait = Process.monitor(subscriber)
    Process.exit(subscriber, :kill)
    assert_receive {:DOWN, ^wait, :process, _, :killed}

    :ok = Terminal.write(terminal, "echo st''ill\n")
    await(terminal, ~r/still/)

    Process.unlink(terminal)
    Process.exit(terminal, :kill)
    assert gone_within?(pid)
  end
end
