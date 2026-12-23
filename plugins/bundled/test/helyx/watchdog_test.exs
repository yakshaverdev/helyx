defmodule Helyx.WatchdogTest do
  # Direct tests of the perl watchdog through the launcher: marker/go-ahead
  # protocol, status passthrough, open stdin cap, preamble limit, and deadlines.
  use ExUnit.Case, async: true

  import Helyx.Test.OSHelpers

  alias Helyx.Test.Events
  alias Helyx.Test.Hands
  alias Helyx.Watchdog

  defp open(command, opts \\ []) do
    argv = [Keyword.get(opts, :bash, "bash"), "-c", command]
    feed = Keyword.get(opts, :feed, -1)

    {exe, port_opts} =
      case Keyword.fetch(opts, :grace_ms) do
        {:ok, grace} -> Watchdog.launcher(argv, File.cwd!(), "nonce", feed, grace)
        :error -> Watchdog.launcher(argv, File.cwd!(), "nonce", feed)
      end

    Port.open({:spawn_executable, exe}, port_opts)
  end

  defp open_ready(command, opts) do
    port = open(command, opts)
    {group, rest} = read_marker(port)
    true = Port.command(port, Keyword.get(opts, :input, "\n"))
    assert await(port, rest, "ready\n") == ""
    {port, group}
  end

  defp read_marker(port) do
    receive do
      {^port, {:data, data}} ->
        ["nonce " <> group, rest] = String.split(data, "\n", parts: 2)
        {String.to_integer(group), rest}
    after
      Events.wait_ms() -> flunk("no group marker")
    end
  end

  defp await(port, acc, text) do
    case String.split(acc, text, parts: 2) do
      ["", rest] ->
        rest

      _ ->
        receive do
          {^port, {:data, data}} -> await(port, acc <> data, text)
        after
          Events.wait_ms() -> flunk("no #{inspect(text)}; got #{inspect(acc)}")
        end
    end
  end

  defp collect(port, acc) do
    receive do
      {^port, {:data, data}} -> collect(port, acc <> data)
      {^port, {:exit_status, status}} -> {acc, status}
    after
      Events.wait_ms() -> flunk("no exit status; got #{inspect(acc)}")
    end
  end

  test "command exit, signal death, and failed exec pass output and status through" do
    missing = "cannot run /nonexistent/bash: No such file or directory\n"

    for {cmd, opts, expected_out, expected_status} <- [
          {"echo out; echo err >&2; exit 3", [], "out\nerr\n", 3},
          {"kill -TERM $$", [], nil, 143},
          {"echo ran", [bash: "/nonexistent/bash"], missing, 127}
        ] do
      port = open(cmd, opts)
      {group, rest} = read_marker(port)
      assert group > 1
      true = Port.command(port, "\n")
      {out, status} = collect(port, rest)
      assert status == expected_status
      if expected_out, do: assert(out == expected_out)
    end
  end

  test "closing the port kills the group across closed, TERM-ignoring, and open stdin" do
    big_input = ["\n", :binary.copy("x", 1_000_000)]

    for {cmd, opts} <- [
          {"echo ready; sleep 30", []},
          {"trap '' TERM; echo ready; sleep 30", []},
          {"echo ready; sleep 30", [feed: -2, input: big_input]},
          {"cat; sleep 30", [feed: -2, input: "\nready\n"]}
        ] do
      {port, group} = open_ready(cmd, opts)
      Port.close(port)
      assert group_gone_within?(group)
    end
  end

  # Check at 1 s (past default 500 ms grace) with 9 s load margin; KILL arrives at 10 s.
  @load_grace_ms 10_000

  @tag :slow
  test "a longer grace holds the KILL until its limit" do
    {port, group} = open_ready("trap '' TERM; echo ready; sleep 60", grace_ms: @load_grace_ms)
    Port.close(port)
    Process.sleep(1_000)
    assert os_alive?("-#{group}")
    assert group_gone_within?(group, 20_000)
  end

  @tag :tmp_dir
  test "closing the port kills a held child before go-ahead and when stopped", %{tmp_dir: dir} do
    ran = Path.join(dir, "ran")
    port = open("touch #{ran}")
    {group, ""} = read_marker(port)
    Port.close(port)
    assert group_gone_within?(group)
    refute File.exists?(ran)

    port = open("echo ran")
    {group, ""} = read_marker(port)
    {_, 0} = signal_group("STOP", group)
    true = Port.command(port, "\n")
    Port.close(port)
    assert group_gone_within?(group)
  end

  describe "input (#10)" do
    test "open input gives distinct handles, honors NUL EOF, and survives early child close" do
      Hands.fake(self())
      argv = ["bash", "-c", "cat; echo done"]
      assert {:started, port, "", handles} = Watchdog.start(argv, File.cwd!(), :open)
      assert [{:command, group, command}, {:watchdog, os_pid, watchdog}] = handles
      assert is_integer(group) and is_integer(os_pid)
      assert is_reference(command) and is_reference(watchdog) and command != watchdog
      assert_received {:held, {:watchdog, ^os_pid, ^watchdog}}
      assert_received {:held, {:command, ^group, ^command}}

      Watchdog.write(port, "one\n")
      assert await(port, "", "one\n") == ""
      Watchdog.write(port, ["two\n", <<0>>, "dropped\n"])
      assert collect(port, "") == {"two\ndone\n", 0}
      Watchdog.close(port)

      port = open("exec 0<&-; sleep 0.2; echo still", feed: -2)
      {_group, rest} = read_marker(port)
      true = Port.command(port, ["\n", :binary.copy("x", 1_000_000)])
      assert collect(port, rest) == {"still\n", 0}
    end

    # Unread child buffers up to the watchdog cap plus OS pipe capacity (<= 65,536 B).
    test "enforces the stdin cap in bytes for ASCII and multibyte input (#196)" do
      Process.flag(:trap_exit, true)

      for {over, stopped?} <- [{0, false}, {65_537, true}], text <- ["x", "é"] do
        assert_stdin_cap(over, stopped?, text)
      end
    end

    defp assert_stdin_cap(over, stopped?, text) do
      {port, group} = open_ready("echo ready; exec sleep 30", feed: -2)
      size = Watchdog.stdin_max_bytes() + over
      true = Port.command(port, :binary.part(:binary.copy(text, size), 0, size))

      if stopped? do
        # Port may close with :epipe instead of :exit_status if a write is still queued.
        receive do
          {^port, {:exit_status, status}} -> assert status == 143
          {:EXIT, ^port, reason} -> assert reason == :epipe
        after
          Events.wait_ms() -> flunk("the watchdog did not stop the command")
        end

        assert group_gone_within?(group)
      else
        refute_receive {^port, {:exit_status, _}}, 500
        refute_received {:EXIT, ^port, _}
        assert os_alive?("-#{group}")
        Port.close(port)
        assert group_gone_within?(group)
      end
    end

    test "the stdin cap counts unread bytes, not cumulative bytes read (#196)" do
      port = open("cat", feed: -2)
      {_group, ""} = read_marker(port)
      true = Port.command(port, "\n")
      part = :binary.copy("x", div(Watchdog.stdin_max_bytes(), 2))

      for _ <- 1..3 do
        true = Port.command(port, part)
        await_bytes(port, byte_size(part))
      end

      true = Port.command(port, <<0>>)
      assert collect(port, "") == {"", 0}
    end

    # Reads `n` echoed bytes from `cat`, confirming each chunk drained through the watchdog.
    defp await_bytes(_port, 0), do: :ok

    defp await_bytes(port, n) do
      receive do
        {^port, {:data, data}} when byte_size(data) <= n -> await_bytes(port, n - byte_size(data))
      after
        Events.wait_ms() -> flunk("#{n} bytes of output did not arrive")
      end
    end
  end

  describe "the preamble limit of the marker read (issue #52)" do
    # A ref stands for the port; only partial lines under 4096 bytes wait for more messages.
    defp marker(buffer), do: Watchdog.read_marker(make_ref(), "N", "", buffer)

    test "enforces the 4096-byte preamble limit across single, multi-line, UTF-8, and chunks" do
      # "N 4242\n" is 7 B, so it fits after <= 4088 B of noise + "\n" (4096 B total).
      dup = &String.duplicate/2
      lines = dup.(dup.("x", 99) <> "\n", 40)
      mb = dup.("é", 2043) <> "xx"
      tail = "\nN 4242\n"
      assert byte_size(mb) == 4088

      for noise <- [dup.("x", 4087), dup.("x", 4088), mb, lines <> dup.("y", 88)] do
        assert marker(noise <> "\nN 4242\nout") == {4242, noise <> "\nout"}
      end

      for buf <- ["é" <> mb <> tail, lines <> dup.("y", 89) <> tail, dup.("x", 4096)] do
        assert marker(buf) == {:no_marker, buf}
      end

      for line <- ["N 4242", "N 0"], over <- [1, 2, 100] do
        buf = dup.("x", 4096 - byte_size(line) - 2 + over) <> "\n#{line}\nout"
        assert marker(buf) == {:no_marker, buf}
      end

      # Chunk splits preserve the 4096 B boundary; a 4095 B partial line waits until exit.
      for {size, expected} <- [{4088, &{4242, &1}}, {4089, &{:no_marker, &1 <> "N 4242\n"}}] do
        port = make_ref()
        noise = dup.("x", size) <> "\n"
        send(self(), {port, {:data, "N 42"}})
        send(self(), {port, {:data, "42\n"}})
        assert Watchdog.read_marker(port, "N", "", noise) == expected.(noise)
      end

      port = make_ref()
      send(self(), {port, {:exit_status, 2}})
      under = dup.("x", 4095)
      assert Watchdog.read_marker(port, "N", "", under) == {:no_marker, under}
    end

    test "parses not-started markers after noise and ignores forged or invalid marker lines" do
      assert marker("perl: warning\nN 0\nwhy") == {:not_started, "perl: warning\nwhy"}

      for forged <- ["4242", "0", "M 4242", "N 4242 1", "N  4242", " N 4242", "N 1", "N -5"] do
        assert marker("#{forged}\nN 77\n") == {77, "#{forged}\n"}
      end
    end
  end

  describe "the deadline of a start (docs/features/mcp-client.md, slice 9)" do
    @late "the perl watchdog gave no marker before the deadline"
    # 2 s load margin so the marker read finishes before the deadline in full runs.
    @load_marker_ms 2_000

    # Stub executable in place of perl that prints `line` (`$4` = nonce) and waits for stdin EOF.
    defp stall(dir, line) do
      path = Path.join(dir, "stall-#{System.unique_integer([:positive])}")
      File.write!(path, "#!/bin/sh\n#{line}\nread x\n")
      File.chmod!(path, 0o755)
      path
    end

    defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

    @tag :tmp_dir
    test "marker/reason read deadlines drop holds; no-deadline start runs", %{tmp_dir: dir} do
      Hands.fake()

      for line <- ["", ~S|echo "$4 0"|] do
        opts = [deadline: deadline(200), watchdog_exe: stall(dir, line)]
        assert Watchdog.start(["true"], dir, :open, opts) == {:error, @late}
        # Stalled stub sees stdin EOF and exits, so release confirms it and drops the hold.
        assert Hands.held() == []
      end

      assert {:started, port, "", _handles} = Watchdog.start(["true"], dir, nil)
      assert collect(port, "") == {"", 0}
    end

    @tag :tmp_dir
    @tag :slow
    test "a deadline passing during command hold never writes go-ahead", %{tmp_dir: dir} do
      test = self()
      until = deadline(@load_marker_ms)
      hands = spawn_link(fn -> hands(test, until) end)
      ran = Path.join(dir, "ran")

      start =
        Task.async(fn ->
          Process.put(:helyx_hands, hands)
          Watchdog.start(["sh", "-c", "touch #{ran}"], dir, nil, deadline: until)
        end)

      assert Task.await(start, Events.wait_ms()) == {:error, @late}
      assert_received {:call, {:hold, {:watchdog, _, _}}}
      assert_received {:command_hold, group}
      # Without the go-ahead, closing the port kills the held command before it runs.
      assert group_gone_within?(group)
      refute File.exists?(ran)
    end

    # Delays the :command hold reply until `until` passes so the deadline expires mid-hold.
    defp hands(test, until) do
      receive do
        {:"$gen_call", from, {:hold, {:command, group, _}}} ->
          send(test, {:command_hold, group})
          wait_until(until)
          GenServer.reply(from, :ok)

        {:"$gen_call", from, msg} ->
          send(test, {:call, msg})
          GenServer.reply(from, :ok)
      end

      hands(test, until)
    end

    defp wait_until(until) do
      if System.monotonic_time(:millisecond) < until do
        Process.sleep(5)
        wait_until(until)
      end
    end
  end
end
