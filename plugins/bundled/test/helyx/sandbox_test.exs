defmodule Helyx.SandboxTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Sandbox

  @moduletag :tmp_dir

  describe "seatbelt_profile/2" do
    test "builds allowlist with write_root, cwd, standard temp/dev paths, and extra_write",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      work = Path.join(dir, "work")
      extra = Path.join(dir, "extra")
      home = Path.join(dir, "home")

      profile =
        Sandbox.seatbelt_profile(work, repo_root: repo, extra_write: [extra], home: home)

      assert profile =~ "(version 1)"
      assert profile =~ "(allow default)"
      assert profile =~ "(deny file-write*)"
      assert profile =~ ~s[(subpath "#{repo}")]
      assert profile =~ ~s[(subpath "#{work}")]
      assert profile =~ ~s[(subpath "#{extra}")]
      assert profile =~ ~s[(subpath "/tmp")]
      assert profile =~ ~s[(subpath "/private/tmp")]
      assert profile =~ ~s[(subpath "/var/folders")]
      assert profile =~ ~s[(subpath "/private/var/folders")]
      assert profile =~ ~s[(literal "/dev/null")]
      assert profile =~ ~s[(literal "/dev/tty")]
      assert profile =~ ~s[(subpath "/dev/fd")]
      refute profile =~ "(deny network*)"
    end

    test "includes both expanded and realpath for symlinked roots and deduplicates",
         %{tmp_dir: dir} do
      real = Path.join(dir, "real_repo")
      link = Path.join(dir, "link_repo")
      File.mkdir_p!(real)
      File.ln_s!(real, link)

      profile = Sandbox.seatbelt_profile(link, repo_root: link, home: nil)

      assert profile =~ ~s[(subpath "#{link}")]
      assert profile =~ ~s[(subpath "#{real}")]
      # Deduplicated: each path appears once.
      assert length(Regex.scan(~r/\(subpath "#{Regex.escape(real)}"\)/, profile)) == 1
    end

    test "escapes backslashes and double-quotes and rejects NUL bytes" do
      tricky = ~S|/tmp/dir with "quotes" and \slash|
      profile = Sandbox.seatbelt_profile(tricky, repo_root: tricky, home: nil)

      assert profile =~ ~S|(subpath "/tmp/dir with \"quotes\" and \\slash")|

      assert_raise ArgumentError, ~r/NUL/, fn ->
        Sandbox.seatbelt_profile("/tmp/bad" <> <<0>> <> "dir", home: nil)
      end

      assert_raise ArgumentError, ~r/NUL/, fn ->
        Sandbox.seatbelt_profile("/tmp/ok", repo_root: "/tmp/bad" <> <<0>>, home: nil)
      end
    end

    test "denies sensitive home credential paths unless ancestor of write_root or cwd",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      work = Path.join(dir, "work")

      profile = Sandbox.seatbelt_profile(work, repo_root: work, home: home)

      assert profile =~ "(deny file-read-data"

      for rel <- [".ssh", ".gnupg", ".aws", ".kube", ".config/gh"] do
        assert profile =~ ~s[(subpath "#{Path.join(home, rel)}")]
      end

      for rel <- [".netrc", ".npmrc"] do
        assert profile =~ ~s[(literal "#{Path.join(home, rel)}")]
      end

      # When cwd is inside ~/.ssh, ~/.ssh is not denied, while others still are.
      ssh_sub = Path.join([home, ".ssh", "keys"])
      in_ssh = Sandbox.seatbelt_profile(ssh_sub, repo_root: ssh_sub, home: home)
      refute in_ssh =~ ~s[(subpath "#{Path.join(home, ".ssh")}")]
      assert in_ssh =~ ~s[(subpath "#{Path.join(home, ".gnupg")}")]

      # A sibling prefix (~/.ssh2) is NOT a descendant of ~/.ssh, so ~/.ssh stays denied.
      ssh_sibling = Path.join(home, ".ssh2")
      sibling_profile = Sandbox.seatbelt_profile(ssh_sibling, repo_root: ssh_sibling, home: home)
      assert sibling_profile =~ ~s[(subpath "#{Path.join(home, ".ssh")}")]

      # When home is nil, no empty (deny file-read-data) block is emitted.
      no_home = Sandbox.seatbelt_profile(work, repo_root: work, home: nil)
      refute no_home =~ "deny file-read-data"
    end

    test "adds (deny network*) only when network: false", %{tmp_dir: dir} do
      refute Sandbox.seatbelt_profile(dir, home: nil) =~ "(deny network*)"
      assert Sandbox.seatbelt_profile(dir, home: nil, network: false) =~ "(deny network*)"
    end
  end

  describe "bwrap_args/3" do
    test "mounts read-only root, /dev, /proc, /tmp before writable binds so /tmp subdirs work",
         %{tmp_dir: dir} do
      tmp_cwd = "/tmp/helyx_sandbox_unit_cwd"
      extra_exists = Path.join(dir, "extra_ok")
      extra_missing = Path.join(dir, "extra_missing")
      File.mkdir_p!(extra_exists)

      args =
        Sandbox.bwrap_args(
          ["/bin/bash", "-c", "pwd"],
          tmp_cwd,
          repo_root: tmp_cwd,
          extra_write: [extra_exists, extra_missing],
          home: nil
        )

      assert Enum.take(args, 11) == [
               "bwrap",
               "--die-with-parent",
               "--ro-bind",
               "/",
               "/",
               "--dev",
               "/dev",
               "--proc",
               "/proc",
               "--tmpfs",
               "/tmp"
             ]

      tmpfs_idx = Enum.find_index(args, &(&1 == "--tmpfs"))
      bind_idx = Enum.find_index(args, &(&1 == "--bind"))
      assert tmpfs_idx < bind_idx

      assert has_sequence?(args, ["--bind", tmp_cwd, tmp_cwd])
      assert has_sequence?(args, ["--bind", extra_exists, extra_exists])
      refute has_sequence?(args, ["--bind", extra_missing, extra_missing])
      assert Enum.take(args, -6) == ["--chdir", tmp_cwd, "--", "/bin/bash", "-c", "pwd"]
    end

    test "binds cwd separately only when outside write_root", %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      inside = Path.join(repo, "sub")
      outside = Path.join(dir, "other")

      inside_args = Sandbox.bwrap_args(["true"], inside, repo_root: repo, home: nil)
      assert has_sequence?(inside_args, ["--bind", repo, repo])
      refute has_sequence?(inside_args, ["--bind", inside, inside])

      outside_args = Sandbox.bwrap_args(["true"], outside, repo_root: repo, home: nil)
      assert has_sequence?(outside_args, ["--bind", repo, repo])
      assert has_sequence?(outside_args, ["--bind", outside, outside])
    end

    test "masks existing sensitive home dirs/files and skips missing or ancestor paths",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      work = Path.join(dir, "work")
      ssh = Path.join(home, ".ssh")
      gh = Path.join([home, ".config", "gh"])
      netrc = Path.join(home, ".netrc")
      File.mkdir_p!(work)
      File.mkdir_p!(ssh)
      File.mkdir_p!(gh)
      File.write!(netrc, "machine example password secret\n")

      args = Sandbox.bwrap_args(["true"], work, repo_root: work, home: home)

      assert has_sequence?(args, ["--tmpfs", ssh])
      assert has_sequence?(args, ["--tmpfs", gh])
      assert has_sequence?(args, ["--ro-bind", "/dev/null", netrc])
      # Non-existent sensitive paths are not mounted.
      refute has_sequence?(args, ["--tmpfs", Path.join(home, ".aws")])
      refute has_sequence?(args, ["--ro-bind", "/dev/null", Path.join(home, ".npmrc")])

      # When cwd is inside ~/.ssh, ~/.ssh is NOT masked while other sensitive paths still are.
      ssh_sub = Path.join(ssh, "sub")
      File.mkdir_p!(ssh_sub)
      in_ssh = Sandbox.bwrap_args(["true"], ssh_sub, repo_root: ssh_sub, home: home)
      refute has_sequence?(in_ssh, ["--tmpfs", ssh])
      assert has_sequence?(in_ssh, ["--tmpfs", gh])
      assert has_sequence?(in_ssh, ["--ro-bind", "/dev/null", netrc])
    end

    test "adds --unshare-net only when network: false", %{tmp_dir: dir} do
      refute "--unshare-net" in Sandbox.bwrap_args(["true"], dir, home: nil)
      assert "--unshare-net" in Sandbox.bwrap_args(["true"], dir, home: nil, network: false)
    end
  end

  describe "wrap/3 dispatch and fallback" do
    test "wraps with sandbox-exec on macOS when present", %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]

      wrapped =
        Sandbox.wrap(argv, dir,
          os: {:unix, :darwin},
          sandbox_exec_exists?: true,
          home: nil
        )

      assert ["/usr/bin/sandbox-exec", "-p", profile, "--", "/bin/bash", "-c", "echo hi"] =
               wrapped

      assert profile =~ "(version 1)"
      assert profile =~ ~s[(subpath "#{dir}")]
    end

    test "warns once and falls back when bwrap is missing or probe fails", %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]
      warn_key = {__MODULE__, :warn_missing, System.unique_integer([:positive])}
      on_exit(fn -> :persistent_term.erase(warn_key) end)

      log1 =
        capture_log(fn ->
          assert Sandbox.wrap(argv, dir,
                   os: {:unix, :linux},
                   bwrap_probe: fn -> {:unavailable, :missing} end,
                   warn_key: warn_key
                 ) == argv
        end)

      assert log1 =~ "bwrap not found"

      log2 =
        capture_log(fn ->
          assert Sandbox.wrap(argv, dir,
                   os: {:unix, :linux},
                   bwrap_probe: fn -> {:unavailable, :missing} end,
                   warn_key: warn_key
                 ) == argv
        end)

      assert log2 == ""
    end

    test "warns once and falls back on unsupported OS", %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]
      warn_key = {__MODULE__, :warn_os, System.unique_integer([:positive])}
      on_exit(fn -> :persistent_term.erase(warn_key) end)

      log =
        capture_log(fn ->
          assert Sandbox.wrap(argv, dir, os: {:win32, :nt}, warn_key: warn_key) == argv
        end)

      assert log =~ "unsupported OS"
    end

    test "bypasses wrapping when disabled via opts", %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]
      assert Sandbox.wrap(argv, dir, :off) == argv
      assert Sandbox.wrap(argv, dir, enabled: false) == argv
      assert Sandbox.wrap(argv, "") == argv
    end
  end

  defp has_sequence?(list, sub) when length(sub) > length(list), do: false

  defp has_sequence?([_ | tail] = list, sub) do
    Enum.take(list, length(sub)) == sub or has_sequence?(tail, sub)
  end
end

defmodule Helyx.Sandbox.ConfigAndLiveTest do
  # Mutates application env (`:bash_sandbox`, `:approval_hook`) and `HOME` for
  # config and live OS sandbox integration tests.
  use ExUnit.Case, async: false

  alias Helyx.Sandbox

  @moduletag :tmp_dir

  setup do
    Helyx.Test.Hands.fake()
    prev_sandbox = Application.fetch_env(:helyx_plugins, :bash_sandbox)
    prev_approval = Application.fetch_env(:helyx_plugins, :approval_hook)

    on_exit(fn ->
      restore_env(:helyx_plugins, :bash_sandbox, prev_sandbox)
      restore_env(:helyx_plugins, :approval_hook, prev_approval)
    end)

    :ok
  end

  defp restore_env(app, key, {:ok, val}), do: Application.put_env(app, key, val)
  defp restore_env(app, key, :error), do: Application.delete_env(app, key)

  defp put_os_env(name, value) do
    old = System.get_env(name)
    System.put_env(name, value)

    on_exit(fn ->
      if old, do: System.put_env(name, old), else: System.delete_env(name)
    end)
  end

  test ":off and [enabled: false] app config bypass wrapping", %{tmp_dir: dir} do
    argv = ["/bin/bash", "-c", "true"]

    Application.put_env(:helyx_plugins, :bash_sandbox, :off)
    assert Sandbox.wrap(argv, dir) == argv

    Application.put_env(:helyx_plugins, :bash_sandbox, enabled: false)
    assert Sandbox.wrap(argv, dir) == argv
  end

  test "resolves write_root from :approval_hook when :repo_root is not passed", %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    sub = Path.join(repo, "sub")
    Application.put_env(:helyx_plugins, :approval_hook, repo_root: repo)

    profile = Sandbox.seatbelt_profile(sub, home: nil)
    assert profile =~ ~s[(subpath "#{repo}")]

    args = Sandbox.bwrap_args(["true"], sub, home: nil)
    assert Enum.chunk_every(args, 3, 1, :discard) |> Enum.member?(["--bind", repo, repo])
  end

  test "live OS sandbox enforces write boundaries and masks sensitive home credentials",
       %{tmp_dir: dir} do
    if Sandbox.available?() do
      work = Path.join(dir, "work")
      outside = Path.join(dir, "outside")
      fake_home = Path.join(dir, "fake_home")
      ssh_dir = Path.join(fake_home, ".ssh")
      netrc = Path.join(fake_home, ".netrc")

      File.mkdir_p!(work)
      File.mkdir_p!(outside)
      File.mkdir_p!(ssh_dir)
      File.write!(Path.join(ssh_dir, "id_rsa"), "TOP-SECRET-SSH-KEY\n")
      File.write!(netrc, "machine api.example password top-secret\n")

      put_os_env("HOME", fake_home)
      Application.put_env(:helyx_plugins, :bash_sandbox, :auto)

      # 1. Writing inside cwd succeeds.
      assert {:ok, "ok\n"} =
               Helyx.Tool.Bash.run(%{"command" => "echo ok > inside.txt && cat inside.txt"}, work)

      assert File.read!(Path.join(work, "inside.txt")) == "ok\n"

      # 2. Writing to a sibling directory outside cwd fails at the OS level,
      # even via python3 or a subshell.
      pwned = Path.join(outside, "pwned")

      assert {:ok, sh_out} =
               Helyx.Tool.Bash.run(%{"command" => "sh -c 'echo x > ../outside/pwned'"}, work)

      assert sh_out =~ "Exit code:"
      refute File.exists?(pwned)

      if System.find_executable("python3") do
        py_cmd = ~s|python3 -c 'open("../outside/pwned", "w").write("x")'|
        assert {:ok, py_out} = Helyx.Tool.Bash.run(%{"command" => py_cmd}, work)
        assert py_out =~ "Exit code:"
        refute File.exists?(pwned)
      end

      # 3. Reading sensitive credential paths under HOME is blocked / empty.
      assert {:ok, ssh_out} =
               Helyx.Tool.Bash.run(%{"command" => "cat \"$HOME/.ssh/id_rsa\""}, work)

      refute ssh_out =~ "TOP-SECRET-SSH-KEY"

      assert {:ok, netrc_out} =
               Helyx.Tool.Bash.run(%{"command" => "cat \"$HOME/.netrc\""}, work)

      refute netrc_out =~ "top-secret"
    end
  end
end
