defmodule Mix.Tasks.Helyx.InstallTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import Helyx.Test.Events, only: [wait_until: 1]

  alias CodingAgent.Lease
  alias Mix.Tasks.Helyx.Install

  @moduletag :tmp_dir

  @dead_pid 999_999_999
  @load_ms 10_000
  @load_ignored_ms 1_000

  # A quote and space in the prefix exercise shell quoting in the launcher.
  setup %{tmp_dir: dir} do
    prefix = Path.join(dir, "it's home")
    File.mkdir_p!(Path.join(prefix, "releases"))
    %{prefix: prefix, bin_dir: Path.join(dir, "bin")}
  end

  defp build(prefix, version) do
    build = Path.join(prefix, "releases/.build-test")
    Enum.each(["bin", "releases"], &File.mkdir_p!(Path.join(build, &1)))
    File.write!(Path.join(build, "releases/start_erl.data"), "16.4 #{version}\n")
    script = Path.join(build, "bin/helyx")
    File.write!(script, ~s(#!/bin/sh\nprintf '%s\\n' "$PWD" "$HELYX_LAUNCHER" "$@"\n))
    File.chmod!(script, 0o755)
    build
  end

  defp install(%{prefix: prefix, bin_dir: bin_dir, tmp_dir: dir}, version, opts \\ []) do
    defaults = [mix_home: Path.join(dir, "isolated_mix_home"), path_env: bin_dir]

    capture_io(fn ->
      Install.install(build(prefix, version), prefix, bin_dir, Keyword.merge(defaults, opts))
    end)
  end

  defp serve_script(prefix, body),
    do: File.write!(Path.join(prefix, "current/bin/helyx"), "#!/bin/sh\n" <> body)

  defp launch(executable, dir, args) do
    opts = [:exit_status, args: args, env: [{~c"OUT", String.to_charlist(dir)}]]
    port = Port.open({:spawn_executable, executable}, opts)
    {:os_pid, pid} = Port.info(port, :os_pid)
    {port, pid}
  end

  defp kill_proc(signal, pid), do: assert({_, 0} = System.cmd("kill", ["-#{signal}", "#{pid}"]))
  defp builds(prefix), do: prefix |> Path.join("releases") |> File.ls!() |> Enum.sort()
  defp current(prefix), do: File.read_link!(Path.join(prefix, "current"))

  describe "mix helyx.install" do
    @describetag :integration

    test "installs the build under its commit and the launcher passes arguments and folder",
         %{prefix: prefix, bin_dir: bin_dir, tmp_dir: dir} = context do
      assert install(context, "0.1.0+abc1234") =~ "installed 0.1.0+abc1234"
      assert builds(prefix) == ["abc1234"] and current(prefix) == "releases/abc1234"

      work = Path.join(dir, "work dir")
      File.mkdir_p!(work)
      args = ["a b", "--resume", "$HOME", "it's"]
      code_bin = Path.join(bin_dir, "helyx-code-cli")

      for bin <- [code_bin, Path.join(bin_dir, "helyx")] do
        {out, 0} = System.cmd(bin, args, cd: work)

        assert String.split(out, "\n", trim: true) ==
                 [Path.expand(work), code_bin] ++
                   ["eval", "System.halt(CodingAgent.CLI.main(System.argv()))"] ++ args
      end
    end

    test "preserves an existing helyx_cli binary in bin_dir or escripts and forwards `new` when installed later",
         %{bin_dir: bin_dir, tmp_dir: dir} = context do
      # Order 1: standalone helyx_cli already in bin_dir.
      File.mkdir_p!(bin_dir)
      standalone = Path.join(bin_dir, "helyx")
      File.write!(standalone, "#!/bin/sh\necho helyx_cli\n")
      File.chmod!(standalone, 0o755)

      output = install(context, "0.1.0+abc1234")
      assert output =~ "keeping existing #{standalone}"
      assert File.read!(standalone) == "#!/bin/sh\necho helyx_cli\n"
      assert File.regular?(Path.join(bin_dir, "helyx-code-cli"))

      # Order 2: Code installed alone writes compat shim; later escript install works for `helyx new`.
      File.rm!(standalone)
      install(context, "0.1.0+bcd2345")
      assert File.regular?(standalone)

      mix_home = Path.join(dir, "escript_mix_home")
      escript_bin = Path.join([mix_home, "escripts", "helyx"])
      File.mkdir_p!(Path.dirname(escript_bin))
      File.write!(escript_bin, "#!/bin/sh\necho escript:$*\n")
      File.chmod!(escript_bin, 0o755)

      {out, 0} = System.cmd(standalone, ["new", "crm"], env: [{"MIX_HOME", mix_home}])
      assert out == "escript:new crm\n"

      # When MIX_HOME/escripts is NOT on PATH, `mix helyx.install` keeps the compat shim
      # so `helyx` never disappears from PATH.
      install(context, "0.1.0+cde3456", path_env: bin_dir)
      assert File.regular?(standalone)

      # Once MIX_HOME/escripts IS on PATH, re-running `mix helyx.install` removes the shadowing shim.
      upgrade_out =
        install(context, "0.1.0+def4567", path_env: "#{bin_dir}:#{Path.dirname(escript_bin)}")

      assert upgrade_out =~ "helyx is provided by #{escript_bin}"
      refute File.exists?(standalone)
      assert File.regular?(Path.join(bin_dir, "helyx-code-cli"))
    end

    test "the launcher isolates serve, translates signals to SIGTERM, and keeps ignored SIGHUP",
         %{prefix: prefix, bin_dir: bin_dir, tmp_dir: dir} = context do
      install(context, "0.1.0+abc1234")
      launcher_bin = Path.join(bin_dir, "helyx")

      serve_script(prefix, ~S"""
      trap 'echo term >"$OUT/signal"; exit 7' TERM
      printf '%s\n' "$@" >"$OUT/args"
      if read -r line; then echo data; else echo end; fi >"$OUT/stdin"
      echo "$$ $(ps -o pgid= -p $$ | tr -d ' ')" >"$OUT/group.tmp" && mv "$OUT/group.tmp" "$OUT/group"
      while :; do sleep 0.1; done
      """)

      # POSIX sh cannot reset a signal that was SIG_IGN on entry, so reset via perl in the test harness.
      perl = System.find_executable("perl")
      reset = ~S|$SIG{shift()} = "DEFAULT"; exec { $ARGV[0] } @ARGV|
      expected_args = "eval\nSystem.halt(CodingAgent.CLI.main(System.argv()))\nserve\n--port\n1\n"

      signals =
        case :os.type() do
          {:unix, :linux} -> ["INT", "TERM", "HUP", "USR1", "IO", "STKFLT", "RTMIN"]
          _other -> ["INT", "TERM", "HUP", "USR1"]
        end

      for signal <- signals do
        out = Path.join(dir, signal)
        File.mkdir_p!(out)
        args = ["-e", reset, signal, launcher_bin, "serve", "--port", "1"]
        {port, pid} = launch(perl, out, args)
        wait_until(fn -> File.exists?(Path.join(out, "group")) end)
        [child, group] = String.split(File.read!(Path.join(out, "group")))
        assert child == group, signal
        refute group == Integer.to_string(pid), signal

        kill_proc(signal, pid)
        assert_receive {^port, {:exit_status, 7}}
        assert File.read!(Path.join(out, "signal")) == "term\n", signal
        assert File.read!(Path.join(out, "args")) == expected_args, signal
        assert File.read!(Path.join(out, "stdin")) == "end\n", signal
      end

      serve_script(prefix, ~S"""
      trap 'echo term >>"$OUT/signal"; exit 7' TERM
      touch "$OUT/started"
      while :; do sleep 0.1; done
      """)

      sh_args = ["-c", ~S|trap "" HUP; exec "$0" serve|, launcher_bin]
      {port, pid} = launch(System.find_executable("sh"), dir, sh_args)
      wait_until(fn -> File.exists?(Path.join(dir, "started")) end)
      kill_proc("HUP", pid)
      refute_receive {^port, {:exit_status, _}}, @load_ignored_ms
      refute File.exists?(Path.join(dir, "signal"))
      kill_proc("INT", pid)
      assert_receive {^port, {:exit_status, 7}}
      assert File.read!(Path.join(dir, "signal")) == "term\n"
    end

    test "rotates builds, prunes stale entries, and respects live vs stale leases",
         %{prefix: prefix} = context do
      install(context, "0.1.0+abc1234")
      marker = Path.join(prefix, "releases/abc1234/bin/helyx")
      before = File.read!(marker)
      install(context, "0.1.0+abc1234")
      assert builds(prefix) == ["abc1234", "abc1234-2"]
      assert current(prefix) == "releases/abc1234-2" and File.read!(marker) == before

      live = Path.join([prefix, "releases", "abc1234", Lease.marker_name()])
      File.write!(live, "#{System.pid()} abc1234\n")
      File.mkdir_p!(Path.join(prefix, "releases/.build-123"))
      File.ln_s!("releases/x", Path.join(prefix, "releases/.current-123"))
      assert install(context, "0.1.0+def5678-dirty") =~ "keeping abc1234: a VM runs from it"
      assert builds(prefix) == ["abc1234", "abc1234-2", "def5678-dirty"]
      assert current(prefix) == "releases/def5678-dirty" and File.exists?(live)

      File.rm!(live)
      install(context, "0.1.0+cde3456")
      assert builds(prefix) == ["cde3456", "def5678-dirty"]

      stale = Path.join([prefix, "releases", "def5678-dirty", Lease.marker_name(@dead_pid)])
      File.write!(stale, "#{@dead_pid} def5678-dirty\n")
      install(context, "0.1.0+abc1234")
      assert builds(prefix) == ["abc1234", "cde3456"]
    end

    test "recovers from unwritable launcher and locked deletion without corrupting current",
         %{prefix: prefix, bin_dir: bin_dir} = context do
      install(context, "0.1.0+abc1234")
      install(context, "0.1.0+bcd2345")
      File.rm!(Path.join(bin_dir, "helyx-code-cli"))
      File.mkdir_p!(Path.join(bin_dir, "helyx-code-cli/x"))
      assert_raise File.RenameError, fn -> install(context, "0.1.0+cde3456") end
      assert current(prefix) == "releases/bcd2345"
      assert builds(prefix) == ["abc1234", "bcd2345", "cde3456"]

      File.rm_rf!(Path.join(bin_dir, "helyx-code-cli"))
      locked = Path.join(prefix, "releases/abc1234")
      File.chmod!(locked, 0o500)
      on_exit(fn -> File.chmod(locked, 0o755) end)

      stderr =
        capture_io(:stderr, fn -> assert install(context, "0.1.0+def4567") =~ "installed" end)

      assert stderr =~ "could not delete" and current(prefix) == "releases/def4567"
      assert Enum.sort(File.ls!(bin_dir)) == ["helyx", "helyx-code-cli"]
      assert builds(prefix) == ["abc1234", "bcd2345", "def4567"]

      File.chmod!(locked, 0o755)
      install(context, "0.1.0+efg5678")
      assert builds(prefix) == ["def4567", "efg5678"]

      # An interrupted upgrade before swapping `current` leaves the previous launcher intact
      # even when the previous release pre-dates `bin/helyx_serve`.
      old_launcher = "#!/bin/sh\necho old-launcher\n"
      File.write!(Path.join(bin_dir, "helyx-code-cli"), old_launcher)
      File.chmod!(Path.join(bin_dir, "helyx-code-cli"), 0o755)
      File.rm!(Path.join(prefix, "releases/efg5678/bin/helyx_serve"))
      File.chmod!(prefix, 0o500)
      on_exit(fn -> File.chmod(prefix, 0o755) end)

      assert_raise File.RenameError, fn -> install(context, "0.1.0+fgh6789") end
      assert File.read!(Path.join(bin_dir, "helyx-code-cli")) == old_launcher
      assert {"old-launcher\n", 0} = System.cmd(Path.join(bin_dir, "helyx-code-cli"), ["serve"])
      File.chmod!(prefix, 0o755)
    end

    test "rejects bad arguments and non-symlink current before making changes",
         %{prefix: prefix, tmp_dir: dir} = context do
      safe = ["--prefix", dir, "--bin-dir", dir]

      for argv <- [["--bogus"], ["extra"], ["-="], ["--prefix"], ["-\xFF"]] do
        assert_raise Mix.Error, ~r/^usage: mix helyx.install/, fn -> Install.run(safe ++ argv) end
      end

      File.mkdir_p!(Path.join(prefix, "current"))
      assert_raise CaseClauseError, ~r/:einval/, fn -> install(context, "0.1.0+abc1234") end
      assert builds(prefix) == [".build-test"]
    end
  end

  @tag :slow
  test "the launcher sends SIGTERM again until the release script ends",
       %{prefix: prefix, bin_dir: bin_dir, tmp_dir: dir} = context do
    install(context, "0.1.0+abc1234")

    serve_script(prefix, ~S"""
    n=0
    trap 'n=$((n + 1)); echo "$n" >>"$OUT/terms"; [ "$n" -lt 2 ] || exit 7' TERM
    touch "$OUT/started"
    while :; do sleep 0.1; done
    """)

    {port, pid} = launch(Path.join(bin_dir, "helyx"), dir, ["serve"])
    wait_until(fn -> File.exists?(Path.join(dir, "started")) end)
    kill_proc("TERM", pid)
    assert_receive {^port, {:exit_status, 7}}, @load_ms
    assert File.read!(Path.join(dir, "terms")) == "1\n2\n"
  end
end
