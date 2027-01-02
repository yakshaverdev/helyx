defmodule Helyx.WatchdogTest do
  # Direct tests of the native watchdog through the launcher: marker/go-ahead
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

  defp read_marker(port, acc \\ "") do
    case String.split(acc, "\n", parts: 2) do
      ["nonce " <> group, rest] ->
        {String.to_integer(group), rest}

      [_] ->
        receive do
          {^port, {:data, data}} -> read_marker(port, acc <> data)
        after
          Events.wait_ms() -> flunk("no group marker; got #{inspect(acc)}")
        end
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

    @tag :tmp_dir
    test "the stdin cap counts unread bytes and preserves data across ring-buffer wraps (#196)",
         %{tmp_dir: dir} do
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

      # Pace partial reads against writes while unread bytes stay buffered so tail wraps past cap.
      out_path = Path.join(dir, "ring.out")
      ctl_path = Path.join(dir, "ring.ctl")
      {_, 0} = System.cmd("mkfifo", [ctl_path])

      script = """
      exec 3>"#{out_path}"
      echo ready
      for i in 1 2 3 4; do
        read _ <"#{ctl_path}"
        head -c 100000 >&3
        echo "step$i"
      done
      read _ <"#{ctl_path}"
      cat >&3
      """

      {port, _group} = open_ready(script, feed: -2)

      # Fill > 64 KiB OS pipe + ~176 KiB into the 256 KiB ring buffer (head = 0).
      wait_drained = fn ->
        Events.wait_until(fn -> Port.info(port, :queue_size) == {:queue_size, 0} end, 5_000)
      end

      first = :binary.copy("A", 240_000)
      true = Port.command(port, first)
      wait_drained.()

      extra =
        for i <- 1..4 do
          # Drain 100 KB (advancing head > 0 while unread bytes stay buffered),
          # then write 120 KB of non-repeating non-NUL bytes so tail wraps past cap.
          File.write!(ctl_path, "go\n")
          assert await(port, "", "step#{i}\n") == ""
          chunk = for n <- 1..30_000, into: "", do: <<i * 100_000 + n::32>>
          chunk = :binary.replace(chunk, <<0>>, <<1>>, [:global])
          true = Port.command(port, chunk)
          wait_drained.()
          chunk
        end

      true = Port.command(port, <<0>>)
      File.write!(ctl_path, "go\n")
      assert collect(port, "") == {"", 0}

      expected = IO.iodata_to_binary([first | extra])
      actual = File.read!(out_path)
      assert byte_size(actual) == byte_size(expected)
      assert :crypto.hash(:sha256, actual) == :crypto.hash(:sha256, expected)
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
      assert marker("warning\nN 0\nwhy") == {:not_started, "warning\nwhy"}

      for forged <- ["4242", "0", "M 4242", "N 4242 1", "N  4242", " N 4242", "N 1", "N -5"] do
        assert marker("#{forged}\nN 77\n") == {77, "#{forged}\n"}
      end
    end

    @tag :tmp_dir
    test "ignores unknown locales and perl env vars, masks/cleans errors, and tracks failed holds",
         %{tmp_dir: dir} do
      Hands.fake()
      assert Watchdog.check() == :ok
      assert {:error, _} = Watchdog.start(["true"], dir, nil, watchdog_exe: nil)

      # Native watchdog is unaffected by unknown locale or PERL5OPT injection.
      env = [
        {"LC_ALL", "xx_NOPE.UTF-8"},
        {"PERL5OPT", "-MNoSuchModule"},
        {"LC_MESSAGES", String.duplicate("x", 5000)}
      ]

      assert {:started, port, "", _handles} = Watchdog.start(["echo", "ok"], dir, nil, env: env)
      assert collect(port, "") == {"ok\n", 0}

      # Missing directory masks `:env` values (including overlapping ones) in start errors.
      gone = Path.join(dir, "gone-AAAbbbCCC-end")
      overlap = [{"HELYX_A", "AAAbbb"}, {"HELYX_B", "bbbCCC"}]
      assert {:error, err} = Watchdog.start(["true"], gone, nil, env: overlap)
      assert err =~ "gone-<env>-end"
      refute err =~ "AAAbbb"
      refute err =~ "bbbCCC"

      # Exiting stub cleans invalid UTF-8 and drops its hold once confirmed gone.
      bad_utf8 = Path.join(dir, "bad-utf8")
      File.write!(bad_utf8, "#!/bin/sh\nprintf 'bad \\351 byte'\nexit 1\n")
      File.chmod!(bad_utf8, 0o755)
      Hands.fake()

      assert Watchdog.start(["true"], dir, nil, watchdog_exe: bad_utf8) ==
               {:error, "the watchdog gave no marker: bad  byte"}

      assert Hands.held() == []

      # Overlong preamble with `:env` suppresses raw bytes; alive stub keeps its hold.
      noisy = Path.join(dir, "noisy")
      File.write!(noisy, "#!/bin/sh\ntrap '' PIPE\nprintf '%5000s' SECRET_VAL\nexec sleep 30\n")
      File.chmod!(noisy, 0o755)
      Hands.fake()

      assert {:error, msg} =
               Watchdog.start(["true"], dir, nil,
                 watchdog_exe: noisy,
                 env: [{"SECRET", "SECRET_VAL"}]
               )

      assert msg ==
               "the watchdog gave no marker: the watchdog wrote 4096 bytes or more, not shown"

      assert [{:watchdog, group, _record}] = Hands.held()
      assert os_alive?("-#{group}")
      signal_group("KILL", group)
    end
  end

  describe "start deadline" do
    @late "the watchdog gave no marker before the deadline"
    # 2 s load margin so the marker read finishes before the deadline in full runs.
    @load_marker_ms 2_000

    # Stub executable in place of the watchdog that prints `line` (`$1` = nonce) and waits for stdin EOF.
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

      for line <- ["", ~S|echo "$1 0"|] do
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
          Process.put(:helyx_session, hands)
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

    @tag :tmp_dir
    @tag :integration
    test "mix compile, clean, and rebuild succeed for the native watchdog compiler", %{
      tmp_dir: dir
    } do
      root = File.cwd!()

      for rel <- [
            "c_src/helyx_watchdog.c",
            "c_src/helyx_quickjs.c",
            "c_src/quickjs/quickjs-amalgam.c",
            "c_src/quickjs/quickjs.h",
            "lib/helyx/native_build.ex",
            "lib/mix/tasks/compile.helyx_watchdog.ex"
          ] do
        dst = Path.join(dir, rel)
        File.mkdir_p!(Path.dirname(dst))
        File.cp!(Path.join(root, rel), dst)
      end

      File.write!(Path.join(dir, "mix.exs"), """
      defmodule WatchdogCompilerProbe.MixProject do
        use Mix.Project

        def project do
          [
            app: :watchdog_compiler_probe,
            version: "0.1.0",
            compilers: Mix.compilers() ++ [:helyx_watchdog]
          ]
        end
      end
      """)

      cache_dir = Path.join(dir, ".cache")
      env = [{"MIX_ENV", "dev"}, {"XDG_CACHE_HOME", cache_dir}]
      bin = Path.join(dir, "priv/helyx_watchdog")
      stamp = Path.join(dir, "priv/.helyx_watchdog.sha256")
      qjs_bin = Path.join(dir, "priv/helyx_quickjs")
      qjs_stamp = Path.join(dir, "priv/.helyx_quickjs.sha256")

      assert {_, 0} = System.cmd("mix", ["compile"], cd: dir, env: env, stderr_to_stdout: true)
      assert File.regular?(bin)
      assert File.regular?(stamp)
      assert File.regular?(qjs_bin)
      assert File.regular?(qjs_stamp)

      assert {_, 0} = System.cmd("mix", ["clean"], cd: dir, env: env, stderr_to_stdout: true)
      refute File.exists?(bin)
      refute File.exists?(stamp)
      refute File.exists?(qjs_bin)
      refute File.exists?(qjs_stamp)

      assert {_, 0} = System.cmd("mix", ["compile"], cd: dir, env: env, stderr_to_stdout: true)
      assert File.regular?(bin)
      assert File.regular?(stamp)
      assert File.regular?(qjs_bin)
      assert File.regular?(qjs_stamp)
    end

    @tag :tmp_dir
    test "HELYX_PREBUILT_WATCHDOG and HELYX_PREBUILT_QUICKJS install without cc and fall back per target on mismatch",
         %{tmp_dir: dir} do
      src_dir = Path.join(dir, "c_src")
      qjs_dir = Path.join(src_dir, "quickjs")
      File.mkdir_p!(qjs_dir)

      wd_src = Path.join(src_dir, "helyx_watchdog.c")
      qjs_src = Path.join(src_dir, "helyx_quickjs.c")
      qjs_h = Path.join(qjs_dir, "quickjs.h")
      qjs_c = Path.join(qjs_dir, "quickjs-amalgam.c")

      File.write!(wd_src, "/* watchdog v1 */\n")
      File.write!(qjs_src, "/* quickjs bridge v1 */\n")
      File.write!(qjs_h, "/* quickjs header v1 */\n")
      File.write!(qjs_c, "/* quickjs amalgam v1 */\n")

      {:ok, wd_sha} = Mix.Tasks.Compile.HelyxWatchdog.source_digest([wd_src])
      {:ok, qjs_sha} = Mix.Tasks.Compile.HelyxWatchdog.source_digest([qjs_src, qjs_h, qjs_c])

      prebuilt_wd = Path.join(dir, "prebuilt_watchdog")
      File.write!(prebuilt_wd, "#!/bin/sh\necho prebuilt-wd-ok\n")
      File.chmod!(prebuilt_wd, 0o755)
      File.write!(prebuilt_wd <> ".src.sha256", wd_sha <> "\n")

      prebuilt_qjs = Path.join(dir, "prebuilt_quickjs")
      File.write!(prebuilt_qjs, "#!/bin/sh\necho prebuilt-qjs-ok\n")
      File.chmod!(prebuilt_qjs, 0o755)
      File.write!(prebuilt_qjs <> ".src.sha256", qjs_sha <> "\n")

      parent = self()

      fallback = fn targets, _opts ->
        send(parent, {:native_build_invoked, targets})
        {:ok, []}
      end

      assert {:ok, []} =
               Mix.Tasks.Compile.HelyxWatchdog.compile_in(dir,
                 prebuilt: prebuilt_wd,
                 prebuilt_quickjs: prebuilt_qjs,
                 fallback: fallback
               )

      assert File.read!(Path.join(dir, "priv/helyx_watchdog")) =~ "prebuilt-wd-ok"
      assert File.read!(Path.join(dir, "priv/helyx_quickjs")) =~ "prebuilt-qjs-ok"
      refute_received {:native_build_invoked, _}

      assert {:noop, []} =
               Mix.Tasks.Compile.HelyxWatchdog.compile_in(dir,
                 prebuilt: prebuilt_wd,
                 prebuilt_quickjs: prebuilt_qjs,
                 fallback: fallback
               )

      # Editing quickjs source invalidates only helyx_quickjs and compiles only that target.
      File.write!(qjs_src, "/* quickjs bridge v2 */\n")

      assert {:ok, []} =
               Mix.Tasks.Compile.HelyxWatchdog.compile_in(dir,
                 prebuilt: prebuilt_wd,
                 prebuilt_quickjs: prebuilt_qjs,
                 fallback: fallback
               )

      assert_received {:native_build_invoked, [%{dst: qjs_dst}]}
      assert Path.basename(qjs_dst) == "helyx_quickjs"
    end
  end
end
