defmodule Helyx.SandboxTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Sandbox

  @moduletag :tmp_dir

  describe "seatbelt_profile/2" do
    test "builds allowlist with write_root, standard temp/dev paths, and extra_write without widening to outside cwd",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      work = Path.join(dir, "work")
      extra = Path.join(dir, "extra")
      home = Path.join(dir, "home")

      assert {:ok, profile} =
               Sandbox.seatbelt_profile(work,
                 repo_root: repo,
                 extra_write: [extra],
                 home: home,
                 tmpdir: nil
               )

      assert profile =~ "(version 1)"
      assert profile =~ "(allow default)"
      assert profile =~ "(deny file-write*)"
      assert profile =~ ~s[(subpath "#{repo}")]
      refute profile =~ ~s[(subpath "#{work}")]
      assert profile =~ ~s[(subpath "#{extra}")]
      assert profile =~ ~s[(subpath "/tmp")]
      assert profile =~ ~s[(subpath "/private/tmp")]
      assert profile =~ ~s[(subpath "/var/folders")]
      assert profile =~ ~s[(subpath "/private/var/folders")]
      assert profile =~ ~s[(literal "/dev/null")]
      assert profile =~ ~s[(literal "/dev/tty")]
      assert profile =~ ~s[(subpath "/dev/fd")]
      refute profile =~ "(deny network*)"

      # Without an explicit root, cwd itself is the write_root.
      assert {:ok, cwd_profile} = Sandbox.seatbelt_profile(work, home: nil, tmpdir: nil)
      assert cwd_profile =~ ~s[(subpath "#{work}")]

      # With default_root, outside cwd does not widen writes or suppress sensitive denies.
      ssh = Path.join(home, ".ssh")

      assert {:ok, default_root_profile} =
               Sandbox.seatbelt_profile(ssh,
                 default_root: repo,
                 home: home,
                 tmpdir: nil
               )

      assert default_root_profile =~ ~s[(subpath "#{repo}")]
      assert default_root_profile =~ "(deny file-read-data\n  (subpath \"#{ssh}\")"
      assert default_root_profile =~ "(deny file-write*\n  (subpath \"#{ssh}\")"
    end

    test "includes both expanded and realpath for symlinked roots and deduplicates",
         %{tmp_dir: dir} do
      real = Path.join(dir, "real_repo")
      link = Path.join(dir, "link_repo")
      File.mkdir_p!(real)
      File.ln_s!(real, link)

      assert {:ok, profile} =
               Sandbox.seatbelt_profile(link, repo_root: link, home: nil, tmpdir: nil)

      assert profile =~ ~s[(subpath "#{link}")]
      assert profile =~ ~s[(subpath "#{real}")]
      # Deduplicated: each path appears once.
      assert length(Regex.scan(~r/\(subpath "#{Regex.escape(real)}"\)/, profile)) == 1
    end

    test "escapes backslashes and double-quotes and returns error on NUL bytes" do
      tricky = ~S|/tmp/dir with "quotes" and \slash|

      assert {:ok, profile} =
               Sandbox.seatbelt_profile(tricky, repo_root: tricky, home: nil, tmpdir: nil)

      assert profile =~ ~S|(subpath "/tmp/dir with \"quotes\" and \\slash")|

      assert {:error, msg1} = Sandbox.seatbelt_profile("/tmp/bad" <> <<0>> <> "dir", home: nil)
      assert msg1 =~ "NUL"

      assert {:error, msg2} =
               Sandbox.seatbelt_profile("/tmp/ok", repo_root: "/tmp/bad" <> <<0>>, home: nil)

      assert msg2 =~ "NUL"
    end

    test "denies both reads and writes for sensitive credential paths after allow file-write*",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      work = Path.join(dir, "work")

      assert {:ok, profile} =
               Sandbox.seatbelt_profile(work, repo_root: home, home: home, tmpdir: nil)

      {allow_pos, _} = :binary.match(profile, "(allow file-write*\n")
      {deny_read_pos, _} = :binary.match(profile, "(deny file-read-data\n")
      # Find the sensitive (deny file-write*\n block, not the bare top-level (deny file-write*).
      {deny_write_pos, _} = :binary.match(profile, "(deny file-write*\n")

      assert allow_pos < deny_read_pos
      assert allow_pos < deny_write_pos

      for rel <- [
            ".ssh",
            ".gnupg",
            ".aws",
            ".kube",
            ".config/gh",
            ".config/gcloud",
            ".helyx",
            ".docker",
            ".azure",
            ".claude",
            ".codex",
            ".password-store",
            ".local/share/keyrings"
          ] do
        assert profile =~ ~s[(subpath "#{Path.join(home, rel)}")]
      end

      for rel <- [
            ".netrc",
            ".npmrc",
            ".git-credentials",
            ".pgpass",
            ".cargo/credentials.toml",
            ".config/git/credentials",
            ".pypirc"
          ] do
        assert profile =~ ~s[(literal "#{Path.join(home, rel)}")]
      end

      # When a worktree lives under ~/.helyx/worktrees/..., ~/.helyx is an ancestor so it is skipped.
      wt = Path.join([home, ".helyx", "worktrees", "wt1"])
      assert {:ok, wt_profile} = Sandbox.seatbelt_profile(wt, repo_root: wt, home: home)
      refute wt_profile =~ ~s[(subpath "#{Path.join(home, ".helyx")}")]
      assert wt_profile =~ ~s[(subpath "#{Path.join(home, ".ssh")}")]
      assert wt_profile =~ ~s[(subpath "#{Path.join(home, ".docker")}")]

      # A sibling prefix (~/.ssh2) is NOT a descendant of ~/.ssh, so ~/.ssh stays denied.
      ssh_sibling = Path.join(home, ".ssh2")

      assert {:ok, sibling_profile} =
               Sandbox.seatbelt_profile(ssh_sibling, repo_root: ssh_sibling, home: home)

      assert sibling_profile =~ ~s[(subpath "#{Path.join(home, ".ssh")}")]

      # When home is nil, no sensitive deny blocks are emitted (only protected write denies remain).
      assert {:ok, no_home} = Sandbox.seatbelt_profile(work, repo_root: work, home: nil)
      refute no_home =~ "deny file-read-data"
      refute no_home =~ ".ssh"
      assert no_home =~ ~s[(literal "#{Path.join([work, ".helyx", "safe_mode"])}")]
    end

    test "denies writes to .git/hooks, .git/config, and .helyx/safe_mode after allow file-write* for regular repos and worktrees",
         %{tmp_dir: dir} do
      # Regular repo accessed via a symlinked root (tests both expanded and
      # realpath, even before hooks/config/safe_mode exist).
      real_repo = Path.join(dir, "real_repo")
      link_repo = Path.join(dir, "link_repo")
      File.mkdir_p!(Path.join(real_repo, ".git"))
      File.mkdir_p!(Path.join(real_repo, "sub"))
      File.ln_s!(real_repo, link_repo)

      assert {:ok, repo_profile} =
               Sandbox.seatbelt_profile(Path.join(link_repo, "sub"),
                 repo_root: link_repo,
                 home: nil,
                 tmpdir: nil
               )

      {allow_pos, _} = :binary.match(repo_profile, "(allow file-write*\n")
      {deny_pos, _} = :binary.match(repo_profile, "(deny file-write*\n")
      assert allow_pos < deny_pos

      for base <- [link_repo, real_repo] do
        assert repo_profile =~ ~s[(literal "#{Path.join(base, ".git")}")]
        assert repo_profile =~ ~s[(subpath "#{Path.join([base, ".git", "hooks"])}")]
        assert repo_profile =~ ~s[(literal "#{Path.join([base, ".git", "config"])}")]
        assert repo_profile =~ ~s[(literal "#{Path.join(base, ".helyx")}")]
        assert repo_profile =~ ~s[(literal "#{Path.join([base, ".helyx", "safe_mode"])}")]
      end

      # Linked worktree (also accessed via symlink): protects commondir, gitdir
      # (plus hooks/config), the worktree `.git` file (expanded + realpath), and `.helyx/safe_mode`.
      main_git = Path.join([dir, "main", ".git"])
      wt_gitdir = Path.join([main_git, "worktrees", "wt1"])
      worktree = Path.join(dir, "wt1")
      link_worktree = Path.join(dir, "link_wt1")
      File.mkdir_p!(wt_gitdir)
      File.mkdir_p!(worktree)
      File.ln_s!(worktree, link_worktree)
      File.write!(Path.join(main_git, "HEAD"), "ref: refs/heads/main\n")
      File.write!(Path.join(worktree, ".git"), "gitdir: ../main/.git/worktrees/wt1\n")
      File.write!(Path.join(wt_gitdir, "gitdir"), Path.join(worktree, ".git") <> "\n")
      File.write!(Path.join(wt_gitdir, "commondir"), "../..\n")

      assert {:ok, wt_profile} =
               Sandbox.seatbelt_profile(link_worktree,
                 repo_root: link_worktree,
                 home: nil,
                 tmpdir: nil
               )

      {wt_allow_pos, _} = :binary.match(wt_profile, "(allow file-write*\n")
      {wt_deny_pos, _} = :binary.match(wt_profile, "(deny file-write*\n")
      assert wt_allow_pos < wt_deny_pos

      for git_dir <- [main_git, wt_gitdir] do
        assert wt_profile =~ ~s[(literal "#{git_dir}")]
        assert wt_profile =~ ~s[(subpath "#{Path.join(git_dir, "hooks")}")]
        assert wt_profile =~ ~s[(literal "#{Path.join(git_dir, "config")}")]
      end

      assert wt_profile =~ ~s[(literal "#{Path.join(link_worktree, ".git")}")]
      assert wt_profile =~ ~s[(literal "#{Path.join(worktree, ".git")}")]
      assert wt_profile =~ ~s[(literal "#{Path.join(worktree, ".helyx")}")]
      assert wt_profile =~ ~s[(literal "#{Path.join([worktree, ".helyx", "safe_mode"])}")]
    end

    test "allows git worktree gitdir and commondir when .git is a file", %{tmp_dir: dir} do
      main_git = Path.join([dir, "main", ".git"])
      wt_gitdir = Path.join([main_git, "worktrees", "wt1"])
      worktree = Path.join(dir, "wt1")
      nested_cwd = Path.join([worktree, "a", "b"])

      File.mkdir_p!(wt_gitdir)
      File.mkdir_p!(nested_cwd)
      File.write!(Path.join(main_git, "HEAD"), "ref: refs/heads/main\n")
      File.write!(Path.join(worktree, ".git"), "gitdir: ../main/.git/worktrees/wt1\n")
      File.write!(Path.join(wt_gitdir, "gitdir"), Path.join(worktree, ".git") <> "\n")
      File.write!(Path.join(wt_gitdir, "commondir"), "../..\n")

      assert {:ok, profile} =
               Sandbox.seatbelt_profile(nested_cwd, repo_root: worktree, home: nil, tmpdir: nil)

      assert profile =~ ~s[(subpath "#{wt_gitdir}")]
      assert profile =~ ~s[(subpath "#{main_git}")]
    end

    test "adds (deny network*) only when network: false", %{tmp_dir: dir} do
      assert {:ok, profile_net} = Sandbox.seatbelt_profile(dir, home: nil)
      refute profile_net =~ "(deny network*)"

      assert {:ok, profile_no_net} = Sandbox.seatbelt_profile(dir, home: nil, network: false)
      assert profile_no_net =~ "(deny network*)"
    end
  end

  describe "bwrap_args/3" do
    test "uses base flags with private --tmpfs /tmp, binds existing dirs, and skips missing repo_root/extra_write",
         %{tmp_dir: dir} do
      work = Path.join(dir, "work")
      extra_exists = Path.join(dir, "extra_ok")
      extra_missing = Path.join(dir, "extra_missing")
      missing_repo = Path.join(dir, "missing_repo")
      File.mkdir_p!(work)
      File.mkdir_p!(extra_exists)

      assert {:ok, args} =
               Sandbox.bwrap_args(
                 ["/bin/bash", "-c", "pwd"],
                 work,
                 repo_root: missing_repo,
                 extra_write: [extra_exists, extra_missing],
                 home: nil,
                 tmpdir: nil
               )

      assert Sandbox.bwrap_base_flags() == [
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

      assert Enum.take(args, 1 + length(Sandbox.bwrap_base_flags())) ==
               ["bwrap" | Sandbox.bwrap_base_flags()]

      refute "--unshare-pid" in args
      refute has_sequence?(args, ["--bind", "/tmp", "/tmp"])
      refute has_sequence?(args, ["--bind", missing_repo, missing_repo])
      refute has_sequence?(args, ["--bind", work, work])
      assert has_sequence?(args, ["--bind", extra_exists, extra_exists])
      refute has_sequence?(args, ["--bind", extra_missing, extra_missing])
      assert Enum.take(args, -6) == ["--chdir", work, "--", "/bin/bash", "-c", "pwd"]

      # When no explicit root is configured, cwd itself is bound writable.
      assert {:ok, cwd_args} =
               Sandbox.bwrap_args(["/bin/bash", "-c", "pwd"], work, home: nil, tmpdir: nil)

      assert has_sequence?(cwd_args, ["--bind", work, work])
    end

    test "binds existing TMPDIR other than /tmp and never bind-mounts /tmp itself",
         %{tmp_dir: dir} do
      work = Path.join(dir, "work")
      custom_tmp = Path.join(dir, "custom_tmp")
      missing_tmp = Path.join(dir, "missing_tmp")
      File.mkdir_p!(work)
      File.mkdir_p!(custom_tmp)

      assert {:ok, args_custom} =
               Sandbox.bwrap_args(["true"], work, repo_root: work, home: nil, tmpdir: custom_tmp)

      assert has_sequence?(args_custom, ["--bind", custom_tmp, custom_tmp])

      assert {:ok, args_missing} =
               Sandbox.bwrap_args(["true"], work, repo_root: work, home: nil, tmpdir: missing_tmp)

      refute has_sequence?(args_missing, ["--bind", missing_tmp, missing_tmp])

      assert {:ok, args_tmp_root} =
               Sandbox.bwrap_args(["true"], work, repo_root: work, home: nil, tmpdir: "/tmp")

      refute has_sequence?(args_tmp_root, ["--bind", "/tmp", "/tmp"])

      if File.dir?("/tmp") do
        tmp_sub = Path.join("/tmp", "helyx_sandbox_tmpdir_#{System.unique_integer([:positive])}")
        File.mkdir_p!(tmp_sub)
        on_exit(fn -> File.rm_rf(tmp_sub) end)

        assert {:ok, args_under_tmp} =
                 Sandbox.bwrap_args(["true"], work, repo_root: work, home: nil, tmpdir: tmp_sub)

        assert has_sequence?(args_under_tmp, ["--bind", tmp_sub, tmp_sub])
      end
    end

    test "ro-binds extra_read paths after --tmpfs /tmp and skips /tmp, /, or missing paths",
         %{tmp_dir: dir} do
      work = Path.join(dir, "work")
      bg_dir = Path.join(dir, "bg_dir")
      missing_read = Path.join(dir, "missing_read")
      File.mkdir_p!(work)
      File.mkdir_p!(bg_dir)

      assert {:ok, args} =
               Sandbox.bwrap_args(["true"], work,
                 repo_root: work,
                 extra_read: [bg_dir, missing_read, "/tmp", "/"],
                 home: nil,
                 tmpdir: nil
               )

      assert sequence_index(args, ["--tmpfs", "/tmp"]) <
               sequence_index(args, ["--ro-bind", bg_dir, bg_dir])

      refute has_sequence?(args, ["--ro-bind", missing_read, missing_read])
      refute has_sequence?(args, ["--ro-bind", "/tmp", "/tmp"])
      assert {:error, msg} = Sandbox.bwrap_args(["true"], work, extra_read: "bad", home: nil)
      assert msg =~ ":extra_read"
    end

    test "ro-binds .git/hooks, .git/config, and .helyx/safe_mode after writable --bind mounts and skips escaping symlinks",
         %{tmp_dir: dir} do
      # Regular repo with hooks, config, and safe_mode.
      repo = Path.join(dir, "repo")
      sub = Path.join(repo, "nested")
      hooks = Path.join([repo, ".git", "hooks"])
      config = Path.join([repo, ".git", "config"])
      safe_mode = Path.join([repo, ".helyx", "safe_mode"])
      File.mkdir_p!(hooks)
      File.mkdir_p!(sub)
      File.mkdir_p!(Path.dirname(safe_mode))
      File.write!(config, "[core]\n")
      File.write!(safe_mode, ~s({"mode":"safe"}))

      assert {:ok, repo_args} =
               Sandbox.bwrap_args(["true"], sub, repo_root: repo, home: nil, tmpdir: nil)

      git_dir = Path.join(repo, ".git")
      helyx_dir = Path.join(repo, ".helyx")
      bind_idx = sequence_index(repo_args, ["--bind", repo, repo])
      git_pin_idx = sequence_index(repo_args, ["--bind", git_dir, git_dir])
      helyx_pin_idx = sequence_index(repo_args, ["--bind", helyx_dir, helyx_dir])

      assert bind_idx < git_pin_idx
      assert bind_idx < helyx_pin_idx
      assert git_pin_idx < sequence_index(repo_args, ["--ro-bind", hooks, hooks])
      assert git_pin_idx < sequence_index(repo_args, ["--ro-bind", config, config])
      assert helyx_pin_idx < sequence_index(repo_args, ["--ro-bind", safe_mode, safe_mode])

      # When write_root is a subdirectory of a repo, parent .git outside write_root is NOT bound writable.
      assert {:ok, sub_root_args} =
               Sandbox.bwrap_args(["true"], sub, repo_root: sub, home: nil, tmpdir: nil)

      refute has_sequence?(sub_root_args, ["--bind", git_dir, git_dir])

      # Linked worktree with hooks/config in commondir, config in gitdir, and `.git` pointer file.
      main_git = Path.join([dir, "main", ".git"])
      main_hooks = Path.join(main_git, "hooks")
      main_config = Path.join(main_git, "config")
      wt_gitdir = Path.join([main_git, "worktrees", "wt1"])
      wt_config = Path.join(wt_gitdir, "config")
      worktree = Path.join(dir, "wt1")
      wt_git_file = Path.join(worktree, ".git")
      link_worktree = Path.join(dir, "link_wt1")
      File.mkdir_p!(main_hooks)
      File.mkdir_p!(wt_gitdir)
      File.mkdir_p!(worktree)
      File.ln_s!(worktree, link_worktree)
      File.write!(Path.join(main_git, "HEAD"), "ref: refs/heads/main\n")
      File.write!(main_config, "[core]\n")
      File.write!(wt_config, "[core]\n")
      File.write!(wt_git_file, "gitdir: ../main/.git/worktrees/wt1\n")
      File.write!(Path.join(wt_gitdir, "gitdir"), wt_git_file <> "\n")
      File.write!(Path.join(wt_gitdir, "commondir"), "../..\n")

      assert {:ok, wt_args} =
               Sandbox.bwrap_args(["true"], link_worktree,
                 repo_root: link_worktree,
                 home: nil,
                 tmpdir: nil
               )

      # Worktree commondir and gitdir are already bound once in write_targets (no duplicate --bind).
      assert count_sequences(wt_args, ["--bind", main_git, main_git]) == 1
      assert count_sequences(wt_args, ["--bind", wt_gitdir, wt_gitdir]) == 1

      last_bind =
        Enum.max([
          sequence_index(wt_args, ["--bind", worktree, worktree]),
          sequence_index(wt_args, ["--bind", main_git, main_git]),
          sequence_index(wt_args, ["--bind", wt_gitdir, wt_gitdir])
        ])

      assert last_bind < sequence_index(wt_args, ["--ro-bind", main_hooks, main_hooks])
      assert last_bind < sequence_index(wt_args, ["--ro-bind", main_config, main_config])
      assert last_bind < sequence_index(wt_args, ["--ro-bind", wt_config, wt_config])
      assert last_bind < sequence_index(wt_args, ["--ro-bind", wt_git_file, wt_git_file])
      assert count_sequences(wt_args, ["--ro-bind", wt_git_file, wt_git_file]) == 1

      # Escaping symlinks at hooks/config/safe_mode are skipped.
      esc_repo = Path.join(dir, "esc_repo")
      outside_dir = Path.join(dir, "outside_hooks")
      outside_file = Path.join(dir, "outside_file")
      File.mkdir_p!(Path.join(esc_repo, ".git"))
      File.mkdir_p!(Path.join(esc_repo, ".helyx"))
      File.mkdir_p!(outside_dir)
      File.write!(outside_file, "x")
      File.ln_s!(outside_dir, Path.join([esc_repo, ".git", "hooks"]))
      File.ln_s!(outside_file, Path.join([esc_repo, ".git", "config"]))
      File.ln_s!(outside_file, Path.join([esc_repo, ".helyx", "safe_mode"]))

      assert {:ok, esc_args} =
               Sandbox.bwrap_args(["true"], esc_repo, repo_root: esc_repo, home: nil, tmpdir: nil)

      refute has_sequence?(esc_args, ["--ro-bind", outside_dir, outside_dir])
      refute has_sequence?(esc_args, ["--ro-bind", outside_file, outside_file])
    end

    test "masks /run/user, docker, and system D-Bus sockets when present on host", %{
      tmp_dir: dir
    } do
      assert "/run/dbus/system_bus_socket" in Sandbox.host_sockets()
      assert "/var/run/dbus/system_bus_socket" in Sandbox.host_sockets()

      work = Path.join(dir, "work")
      File.mkdir_p!(work)

      assert {:ok, args} =
               Sandbox.bwrap_args(["true"], work, repo_root: work, home: nil, tmpdir: nil)

      if File.dir?("/run/user") do
        assert has_sequence?(args, ["--tmpfs", "/run/user"])
      end

      for candidates <- [
            ["/run/docker.sock", "/var/run/docker.sock"],
            ["/run/dbus/system_bus_socket", "/var/run/dbus/system_bus_socket"]
          ],
          Enum.any?(candidates, &File.exists?/1) do
        # Resolved realpath is masked exactly once with /dev/null.
        masked = Enum.map(candidates, &count_sequences(args, ["--ro-bind", "/dev/null", &1]))
        assert Enum.sum(masked) == 1
      end
    end

    test "does not bind cwd writable, unmask host paths, or follow outside git repos when explicit write_root is set",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      inside = Path.join(repo, "sub")
      outside = Path.join(dir, "other")
      home = Path.join(dir, "home")
      ssh = Path.join(home, ".ssh")
      File.mkdir_p!(inside)
      File.mkdir_p!(outside)
      File.mkdir_p!(ssh)

      for opt_key <- [:repo_root, :default_root] do
        assert {:ok, inside_args} =
                 Sandbox.bwrap_args(["true"], inside, [
                   {opt_key, repo},
                   home: nil,
                   tmpdir: nil
                 ])

        assert has_sequence?(inside_args, ["--bind", repo, repo])
        refute has_sequence?(inside_args, ["--bind", inside, inside])
        assert has_sequence?(inside_args, ["--chdir", inside])

        assert {:ok, outside_args} =
                 Sandbox.bwrap_args(["true"], outside, [
                   {opt_key, repo},
                   home: nil,
                   tmpdir: nil
                 ])

        assert has_sequence?(outside_args, ["--bind", repo, repo])
        refute has_sequence?(outside_args, ["--bind", outside, outside])
        assert has_sequence?(outside_args, ["--chdir", outside])

        # cwd pointing at ~/.ssh must NOT bind ~/.ssh writable or unmask it.
        assert {:ok, ssh_args} =
                 Sandbox.bwrap_args(["true"], ssh, [
                   {opt_key, repo},
                   home: home,
                   tmpdir: nil
                 ])

        refute has_sequence?(ssh_args, ["--bind", ssh, ssh])
        assert has_sequence?(ssh_args, ["--tmpfs", ssh])

        # cwd pointing at /tmp or /run/user must NOT bind them writable or unmask /run/user.
        assert {:ok, tmp_args} =
                 Sandbox.bwrap_args(["true"], "/tmp", [
                   {opt_key, repo},
                   home: nil,
                   tmpdir: nil
                 ])

        refute has_sequence?(tmp_args, ["--bind", "/tmp", "/tmp"])

        if File.dir?("/run/user") do
          assert {:ok, run_user_args} =
                   Sandbox.bwrap_args(["true"], "/run/user", [
                     {opt_key, repo},
                     home: nil,
                     tmpdir: nil
                   ])

          refute has_sequence?(run_user_args, ["--bind", "/run/user", "/run/user"])
          assert has_sequence?(run_user_args, ["--tmpfs", "/run/user"])
        end
      end

      # cwd pointing at an outside linked worktree must NOT grant write access to its .git dirs.
      other_main_git = Path.join([dir, "other_main", ".git"])
      other_wt_gitdir = Path.join([other_main_git, "worktrees", "wt1"])
      other_wt = Path.join(dir, "other_wt")
      File.mkdir_p!(other_wt_gitdir)
      File.mkdir_p!(other_wt)
      File.write!(Path.join(other_main_git, "HEAD"), "ref: refs/heads/main\n")
      File.write!(Path.join(other_wt, ".git"), "gitdir: ../other_main/.git/worktrees/wt1\n")
      File.write!(Path.join(other_wt_gitdir, "gitdir"), Path.join(other_wt, ".git") <> "\n")
      File.write!(Path.join(other_wt_gitdir, "commondir"), "../..\n")

      assert {:ok, other_wt_args} =
               Sandbox.bwrap_args(["true"], other_wt,
                 default_root: repo,
                 home: nil,
                 tmpdir: nil
               )

      refute has_sequence?(other_wt_args, ["--bind", other_wt, other_wt])
      refute has_sequence?(other_wt_args, ["--bind", other_main_git, other_main_git])
      refute has_sequence?(other_wt_args, ["--bind", other_wt_gitdir, other_wt_gitdir])

      assert {:ok, other_wt_sbpl} =
               Sandbox.seatbelt_profile(other_wt, default_root: repo, home: nil, tmpdir: nil)

      refute other_wt_sbpl =~ ~s[(subpath "#{other_wt}")]
      refute other_wt_sbpl =~ ~s[(subpath "#{other_main_git}")]
      refute other_wt_sbpl =~ ~s[(subpath "#{other_wt_gitdir}")]
    end

    test "binds git worktree gitdir and commondir writable", %{tmp_dir: dir} do
      main_git = Path.join([dir, "main", ".git"])
      wt_gitdir = Path.join([main_git, "worktrees", "wt1"])
      worktree = Path.join(dir, "wt1")
      nested_cwd = Path.join([worktree, "nested", "dir"])

      File.mkdir_p!(wt_gitdir)
      File.mkdir_p!(nested_cwd)
      File.write!(Path.join(main_git, "HEAD"), "ref: refs/heads/main\n")
      File.write!(Path.join(worktree, ".git"), "gitdir: ../main/.git/worktrees/wt1\n")
      File.write!(Path.join(wt_gitdir, "gitdir"), Path.join(worktree, ".git") <> "\n")
      File.write!(Path.join(wt_gitdir, "commondir"), "../..\n")

      assert {:ok, args} =
               Sandbox.bwrap_args(["true"], nested_cwd,
                 repo_root: worktree,
                 home: nil,
                 tmpdir: nil
               )

      assert has_sequence?(args, ["--bind", main_git, main_git])
      assert has_sequence?(args, ["--bind", wt_gitdir, wt_gitdir])
    end

    test "masks existing sensitive home dirs/files and skips missing or ancestor paths",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      work = Path.join(dir, "work")
      ssh = Path.join(home, ".ssh")
      gh = Path.join([home, ".config", "gh"])
      gcloud = Path.join([home, ".config", "gcloud"])
      helyx = Path.join(home, ".helyx")
      docker = Path.join(home, ".docker")
      azure = Path.join(home, ".azure")
      claude = Path.join(home, ".claude")
      codex = Path.join(home, ".codex")
      pw_store = Path.join(home, ".password-store")
      keyrings = Path.join([home, ".local", "share", "keyrings"])
      netrc = Path.join(home, ".netrc")
      git_creds = Path.join(home, ".git-credentials")
      pgpass = Path.join(home, ".pgpass")
      cargo_creds = Path.join([home, ".cargo", "credentials.toml"])
      xdg_git_creds = Path.join([home, ".config", "git", "credentials"])
      pypirc = Path.join(home, ".pypirc")

      for d <- [work, ssh, gh, gcloud, helyx, docker, azure, claude, codex, pw_store, keyrings],
          do: File.mkdir_p!(d)

      File.mkdir_p!(Path.dirname(cargo_creds))
      File.mkdir_p!(Path.dirname(xdg_git_creds))
      File.write!(netrc, "machine example password secret\n")
      File.write!(git_creds, "https://user:token@github.com\n")
      File.write!(pgpass, "localhost:5432:*:postgres:secret\n")
      File.write!(cargo_creds, "[registry]\ntoken = \"secret\"\n")
      File.write!(xdg_git_creds, "https://user:token@example.com\n")
      File.write!(pypirc, "[pypi]\npassword = secret\n")

      assert {:ok, args} =
               Sandbox.bwrap_args(["true"], work, repo_root: work, home: home, tmpdir: nil)

      for d <- [ssh, gh, gcloud, helyx, docker, azure, claude, codex, pw_store, keyrings] do
        assert has_sequence?(args, ["--tmpfs", d])
      end

      for f <- [netrc, git_creds, pgpass, cargo_creds, xdg_git_creds, pypirc] do
        assert has_sequence?(args, ["--ro-bind", "/dev/null", f])
      end

      # Non-existent sensitive paths are not mounted.
      refute has_sequence?(args, ["--tmpfs", Path.join(home, ".aws")])
      refute has_sequence?(args, ["--ro-bind", "/dev/null", Path.join(home, ".npmrc")])

      # When a worktree lives under ~/.helyx/worktrees/wt1, ~/.helyx is NOT masked while others are.
      helyx_wt = Path.join([helyx, "worktrees", "wt1"])
      File.mkdir_p!(helyx_wt)

      assert {:ok, in_helyx} =
               Sandbox.bwrap_args(["true"], helyx_wt,
                 repo_root: helyx_wt,
                 home: home,
                 tmpdir: nil
               )

      refute has_sequence?(in_helyx, ["--tmpfs", helyx])
      assert has_sequence?(in_helyx, ["--tmpfs", ssh])
      assert has_sequence?(in_helyx, ["--ro-bind", "/dev/null", git_creds])
    end

    test "adds --unshare-net only when network: false", %{tmp_dir: dir} do
      assert {:ok, args_net} = Sandbox.bwrap_args(["true"], dir, home: nil, tmpdir: nil)
      refute "--unshare-net" in args_net

      assert {:ok, args_no_net} =
               Sandbox.bwrap_args(["true"], dir, home: nil, tmpdir: nil, network: false)

      assert "--unshare-net" in args_no_net
    end

    test "returns error on invalid paths or options", %{tmp_dir: dir} do
      assert {:error, msg1} = Sandbox.bwrap_args(["true"], dir <> <<0>>, home: nil)
      assert msg1 =~ "NUL"

      assert {:error, msg2} =
               Sandbox.bwrap_args(["true"], dir, extra_write: [dir <> <<0>>], home: nil)

      assert msg2 =~ "NUL"

      assert {:error, msg3} = Sandbox.bwrap_args(["true"], dir, extra_write: "not-a-list")
      assert msg3 =~ ":extra_write"
    end

    test "ignores hostile .git files attempting to widen sandbox to HOME, ~/.ssh, or via fake commondir",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      ssh = Path.join(home, ".ssh")
      File.mkdir_p!(ssh)

      # Variant 1: .git pointing directly to ~/.ssh
      sub_ssh = Path.join(dir, "attack_ssh")
      File.mkdir_p!(sub_ssh)
      File.write!(Path.join(sub_ssh, ".git"), "gitdir: #{ssh}\n")

      assert {:ok, bwrap_ssh} =
               Sandbox.bwrap_args(["true"], sub_ssh, repo_root: sub_ssh, home: home, tmpdir: nil)

      refute has_sequence?(bwrap_ssh, ["--bind", ssh, ssh])
      assert has_sequence?(bwrap_ssh, ["--tmpfs", ssh])

      assert {:ok, sbpl_ssh} =
               Sandbox.seatbelt_profile(sub_ssh, repo_root: sub_ssh, home: home, tmpdir: nil)

      assert sbpl_ssh =~ "(deny file-read-data\n  (subpath \"#{ssh}\")"
      assert sbpl_ssh =~ "(deny file-write*\n  (subpath \"#{ssh}\")"

      # Variant 2: .git pointing directly to HOME
      sub_home = Path.join(dir, "attack_home")
      File.mkdir_p!(sub_home)
      File.write!(Path.join(sub_home, ".git"), "gitdir: #{home}\n")

      assert {:ok, bwrap_home} =
               Sandbox.bwrap_args(["true"], sub_home,
                 repo_root: sub_home,
                 home: home,
                 tmpdir: nil
               )

      refute has_sequence?(bwrap_home, ["--bind", home, home])

      assert {:ok, sbpl_home} =
               Sandbox.seatbelt_profile(sub_home, repo_root: sub_home, home: home, tmpdir: nil)

      refute sbpl_home =~ ~s[(subpath "#{home}")]

      # Variant 3: fake gitdir inside workspace with hostile commondir pointing to HOME
      sub_common = Path.join(dir, "attack_common")
      fake_gitdir = Path.join([sub_common, "fake", "worktrees", "wt"])
      File.mkdir_p!(fake_gitdir)
      File.write!(Path.join(sub_common, ".git"), "gitdir: #{fake_gitdir}\n")
      File.write!(Path.join(fake_gitdir, "gitdir"), Path.join(sub_common, ".git") <> "\n")
      File.write!(Path.join(fake_gitdir, "commondir"), "#{home}\n")

      assert {:ok, bwrap_common} =
               Sandbox.bwrap_args(["true"], sub_common,
                 repo_root: sub_common,
                 home: home,
                 tmpdir: nil
               )

      refute has_sequence?(bwrap_common, ["--bind", home, home])
      refute has_sequence?(bwrap_common, ["--bind", fake_gitdir, fake_gitdir])

      assert {:ok, sbpl_common} =
               Sandbox.seatbelt_profile(sub_common,
                 repo_root: sub_common,
                 home: home,
                 tmpdir: nil
               )

      refute sbpl_common =~ ~s[(subpath "#{home}")]

      # Variant 4: symlinked .git pointing to another real linked worktree's .git file
      other_main_git = Path.join([dir, "other_main", ".git"])
      other_wt_gitdir = Path.join([other_main_git, "worktrees", "other_wt"])
      other_wt = Path.join(dir, "other_wt")
      File.mkdir_p!(other_wt_gitdir)
      File.mkdir_p!(other_wt)
      File.write!(Path.join(other_main_git, "HEAD"), "ref: refs/heads/main\n")
      File.write!(Path.join(other_wt, ".git"), "gitdir: #{other_wt_gitdir}\n")
      File.write!(Path.join(other_wt_gitdir, "gitdir"), Path.join(other_wt, ".git") <> "\n")
      File.write!(Path.join(other_wt_gitdir, "commondir"), "../..\n")

      sub_symlink = Path.join(dir, "attack_symlink")
      File.mkdir_p!(sub_symlink)
      File.ln_s!(Path.join(other_wt, ".git"), Path.join(sub_symlink, ".git"))

      assert {:ok, bwrap_sym} =
               Sandbox.bwrap_args(["true"], sub_symlink,
                 repo_root: sub_symlink,
                 home: home,
                 tmpdir: nil
               )

      refute has_sequence?(bwrap_sym, ["--bind", other_main_git, other_main_git])
      refute has_sequence?(bwrap_sym, ["--bind", other_wt_gitdir, other_wt_gitdir])

      assert {:ok, sbpl_sym} =
               Sandbox.seatbelt_profile(sub_symlink,
                 repo_root: sub_symlink,
                 home: home,
                 tmpdir: nil
               )

      refute sbpl_sym =~ ~s[(subpath "#{other_main_git}")]
      refute sbpl_sym =~ ~s[(subpath "#{other_wt_gitdir}")]
    end
  end

  describe "wrap/3 dispatch and fallback" do
    test "wraps with sandbox-exec on macOS when present", %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]

      assert {:ok, ["/usr/bin/sandbox-exec", "-p", profile, "--", "/bin/bash", "-c", "echo hi"]} =
               Sandbox.wrap(argv, dir,
                 os: {:unix, :darwin},
                 sandbox_exec_exists?: true,
                 home: nil,
                 tmpdir: nil
               )

      assert profile =~ "(version 1)"
      assert profile =~ ~s[(subpath "#{dir}")]
    end

    test "warns once and falls back when bwrap is missing or probe fails", %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]
      warn_key = {__MODULE__, :warn_missing, System.unique_integer([:positive])}
      probe_key = {__MODULE__, :warn_probe, System.unique_integer([:positive])}

      on_exit(fn ->
        :persistent_term.erase(warn_key)
        :persistent_term.erase(probe_key)
      end)

      log1 =
        capture_log(fn ->
          assert {:ok, ^argv} =
                   Sandbox.wrap(argv, dir,
                     os: {:unix, :linux},
                     bwrap_probe: fn -> {:unavailable, :missing} end,
                     warn_key: warn_key
                   )
        end)

      assert log1 =~ "bwrap not found"

      log2 =
        capture_log(fn ->
          assert {:ok, ^argv} =
                   Sandbox.wrap(argv, dir,
                     os: {:unix, :linux},
                     bwrap_probe: fn -> {:unavailable, :missing} end,
                     warn_key: warn_key
                   )
        end)

      assert log2 == ""

      log_probe =
        capture_log(fn ->
          assert {:ok, ^argv} =
                   Sandbox.wrap(argv, dir,
                     os: {:unix, :linux},
                     bwrap_probe: fn -> {:unavailable, {:probe_failed, 1, "proc restricted"}} end,
                     warn_key: probe_key
                   )
        end)

      assert log_probe =~ "proc restricted"
    end

    test "warns once and falls back on unsupported OS", %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]
      warn_key = {__MODULE__, :warn_os, System.unique_integer([:positive])}
      on_exit(fn -> :persistent_term.erase(warn_key) end)

      log =
        capture_log(fn ->
          assert {:ok, ^argv} = Sandbox.wrap(argv, dir, os: {:win32, :nt}, warn_key: warn_key)
        end)

      assert log =~ "unsupported OS"
    end

    test "bypasses wrapping when disabled via opts or empty cwd (unless required)", %{
      tmp_dir: dir
    } do
      argv = ["/bin/bash", "-c", "echo hi"]
      assert {:ok, ^argv} = Sandbox.wrap(argv, dir, :off)
      assert {:ok, ^argv} = Sandbox.wrap(argv, dir, enabled: false)
      assert {:ok, ^argv} = Sandbox.wrap(argv, "")
      assert {:ok, ^argv} = Sandbox.wrap(argv, "", :off)
      assert {:ok, ^argv} = Sandbox.wrap(argv, "", enabled: false)

      assert {:error, "sandbox required: working directory is empty"} =
               Sandbox.wrap(argv, "", :required)

      assert {:error, "sandbox required: working directory is empty"} =
               Sandbox.wrap(argv, "", required: true)
    end

    test "fails closed when required: true and sandbox is unavailable or OS unsupported",
         %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]

      assert {:error, err_darwin} =
               Sandbox.wrap(argv, dir,
                 required: true,
                 os: {:unix, :darwin},
                 sandbox_exec_exists?: false
               )

      assert err_darwin =~ "sandbox required"
      assert err_darwin =~ "sandbox-exec"

      assert {:error, err_missing} =
               Sandbox.wrap(argv, dir,
                 required: true,
                 os: {:unix, :linux},
                 bwrap_probe: fn -> {:unavailable, :missing} end
               )

      assert err_missing =~ "sandbox required: bwrap not found"

      assert {:error, err_probe} =
               Sandbox.wrap(argv, dir,
                 required: true,
                 os: {:unix, :linux},
                 bwrap_probe: fn -> {:unavailable, {:probe_failed, 1, "no userns"}} end
               )

      assert err_probe =~ "sandbox required: bwrap unavailable"
      assert err_probe =~ "no userns"

      assert {:error, err_os} = Sandbox.wrap(argv, dir, required: true, os: {:win32, :nt})
      assert err_os =~ "sandbox required: unsupported OS"
    end

    test "returns error on NUL bytes or invalid options", %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]
      assert {:error, msg1} = Sandbox.wrap(argv, dir <> <<0>>)
      assert msg1 =~ "NUL"

      assert {:error, msg2} = Sandbox.wrap(argv, dir, enabled: "false")
      assert msg2 =~ ":enabled"

      assert {:error, msg_req} = Sandbox.wrap(argv, dir, required: "true")
      assert msg_req =~ ":required"

      assert {:error, msg3} = Sandbox.wrap(argv, dir, :invalid_atom)
      assert msg3 =~ "invalid sandbox options"
    end
  end

  defp has_sequence?(list, sub), do: sequence_index(list, sub) != nil

  defp sequence_index(list, sub), do: do_sequence_index(list, sub, 0)

  defp do_sequence_index(list, sub, _idx) when length(sub) > length(list), do: nil

  defp do_sequence_index([_ | tail] = list, sub, idx) do
    if Enum.take(list, length(sub)) == sub,
      do: idx,
      else: do_sequence_index(tail, sub, idx + 1)
  end

  defp count_sequences(list, sub) do
    list
    |> Enum.chunk_every(length(sub), 1, :discard)
    |> Enum.count(&(&1 == sub))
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
    if value == nil, do: System.delete_env(name), else: System.put_env(name, value)

    on_exit(fn ->
      if old, do: System.put_env(name, old), else: System.delete_env(name)
    end)
  end

  test ":off and [enabled: false] app config bypass wrapping; :required fails closed when unavailable",
       %{tmp_dir: dir} do
    argv = ["/bin/bash", "-c", "true"]

    Application.put_env(:helyx_plugins, :bash_sandbox, :off)
    assert {:ok, ^argv} = Sandbox.wrap(argv, dir)

    Application.put_env(:helyx_plugins, :bash_sandbox, enabled: false)
    assert {:ok, ^argv} = Sandbox.wrap(argv, dir)

    Application.put_env(:helyx_plugins, :bash_sandbox, :required)

    assert {:error, "sandbox required: working directory is empty"} =
             Sandbox.wrap(argv, "")

    assert {:ok, ^argv} = Sandbox.wrap(argv, "", enabled: false)

    assert {:error, msg} =
             Sandbox.wrap(argv, dir,
               os: {:unix, :linux},
               bwrap_probe: fn -> {:unavailable, :missing} end
             )

    assert msg =~ "sandbox required: bwrap not found"
  end

  test "malformed :bash_sandbox config returns error cleanly from wrap/3 and Bash.run/2",
       %{tmp_dir: dir} do
    Application.put_env(:helyx_plugins, :bash_sandbox, :typo)
    assert {:error, msg} = Sandbox.wrap(["/bin/bash", "-c", "true"], dir)
    assert msg =~ "invalid :bash_sandbox config"

    assert {:error, bash_err} = Helyx.Tool.Bash.run(%{"command" => "true"}, dir)
    assert bash_err =~ "the command did not start: invalid :bash_sandbox config"
  end

  test "resolves write_root with precedence repo_root > approval_hook > default_root > cwd",
       %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    approval_repo = Path.join(dir, "approval_repo")
    default_root = Path.join(dir, "default_root")
    sub = Path.join(approval_repo, "sub")
    for d <- [repo, sub, default_root], do: File.mkdir_p!(d)
    Application.put_env(:helyx_plugins, :approval_hook, repo_root: approval_repo)

    # approval_hook beats default_root and cwd.
    assert {:ok, profile} =
             Sandbox.seatbelt_profile(sub, default_root: default_root, home: nil, tmpdir: nil)

    assert profile =~ ~s[(subpath "#{approval_repo}")]
    refute profile =~ ~s[(subpath "#{default_root}")]

    assert {:ok, args} =
             Sandbox.bwrap_args(["true"], sub, default_root: default_root, home: nil, tmpdir: nil)

    assert Enum.chunk_every(args, 3, 1, :discard)
           |> Enum.member?(["--bind", approval_repo, approval_repo])

    refute Enum.chunk_every(args, 3, 1, :discard)
           |> Enum.member?(["--bind", default_root, default_root])

    # Explicit repo_root beats approval_hook and default_root.
    assert {:ok, repo_args} =
             Sandbox.bwrap_args(["true"], sub,
               repo_root: repo,
               default_root: default_root,
               home: nil,
               tmpdir: nil
             )

    assert Enum.chunk_every(repo_args, 3, 1, :discard) |> Enum.member?(["--bind", repo, repo])

    refute Enum.chunk_every(repo_args, 3, 1, :discard)
           |> Enum.member?(["--bind", approval_repo, approval_repo])
  end

  test "falls back to System.user_home/0 when HOME env var is unset or empty", %{tmp_dir: dir} do
    user_home = System.user_home()

    if is_binary(user_home) and user_home != "" do
      work = Path.join(dir, "work")
      File.mkdir_p!(work)

      for home_val <- [nil, ""] do
        put_os_env("HOME", home_val)
        assert {:ok, profile} = Sandbox.seatbelt_profile(work, repo_root: work, tmpdir: nil)
        assert profile =~ ~s[(subpath "#{Path.join(user_home, ".ssh")}")]
      end
    end
  end

  defp sandbox_ready? do
    cond do
      Sandbox.available?() ->
        true

      System.get_env("CI") == "true" ->
        flunk("OS sandbox (bwrap/sandbox-exec) must be available on CI")

      true ->
        false
    end
  end

  @tag :integration
  test "live OS sandbox enforces write boundaries, masks credentials, and preserves /tmp files",
       %{tmp_dir: dir} do
    if sandbox_ready?() do
      work = Path.join(dir, "work")
      outside = Path.join(dir, "outside")
      fake_home = Path.join(dir, "fake_home")
      ssh_dir = Path.join(fake_home, ".ssh")
      netrc = Path.join(fake_home, ".netrc")
      git_creds = Path.join(fake_home, ".git-credentials")

      File.mkdir_p!(work)
      File.mkdir_p!(outside)
      File.mkdir_p!(ssh_dir)
      File.write!(Path.join(ssh_dir, "id_rsa"), "TOP-SECRET-SSH-KEY\n")
      File.write!(netrc, "machine api.example password top-secret\n")
      File.write!(git_creds, "https://user:ghp_secret@github.com\n")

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

      assert {:ok, creds_out} =
               Helyx.Tool.Bash.run(%{"command" => "cat \"$HOME/.git-credentials\""}, work)

      refute creds_out =~ "ghp_secret"

      # 4. On Linux, /tmp is private (--tmpfs /tmp): host /tmp files are hidden,
      # while an explicit extra_read directory under /tmp is readable and read-only.
      # Host /run/user and docker.sock (when present) are also masked.
      if :os.type() == {:unix, :linux} do
        host_secret =
          Path.join("/tmp", "helyx-host-secret-#{System.unique_integer([:positive])}")

        bg_dir = Path.join("/tmp", "helyx-bg-read-#{System.unique_integer([:positive])}")
        bg_out = Path.join(bg_dir, "job.out")
        File.write!(host_secret, "HOST-TMP-SECRET\n")
        File.mkdir_p!(bg_dir)
        File.write!(bg_out, "BG-OUTPUT\n")

        on_exit(fn ->
          File.rm(host_secret)
          File.rm_rf(bg_dir)
        end)

        assert {:ok, secret_out} =
                 Helyx.Tool.Bash.run(%{"command" => "cat '#{host_secret}'"}, work)

        assert secret_out =~ "Exit code:"
        refute secret_out =~ "HOST-TMP-SECRET"

        Application.put_env(:helyx_plugins, :bash_sandbox, extra_read: [bg_dir])

        assert {:ok, "BG-OUTPUT\n"} =
                 Helyx.Tool.Bash.run(%{"command" => "cat '#{bg_out}'"}, work)

        assert {:ok, ro_write_out} =
                 Helyx.Tool.Bash.run(%{"command" => "echo tamper >> '#{bg_out}'"}, work)

        assert ro_write_out =~ "Exit code:"
        assert File.read!(bg_out) == "BG-OUTPUT\n"

        if File.exists?("/run/docker.sock") do
          assert {:ok, sock_out} =
                   Helyx.Tool.Bash.run(%{"command" => "test -S /run/docker.sock"}, work)

          assert sock_out =~ "Exit code:"
        end

        if File.exists?("/run/dbus/system_bus_socket") do
          assert {:ok, dbus_out} =
                   Helyx.Tool.Bash.run(
                     %{"command" => "test -S /run/dbus/system_bus_socket"},
                     work
                   )

          assert dbus_out =~ "Exit code:"
        end
      end
    end
  end

  @tag :integration
  test "live OS sandbox protects .git/hooks, .git/config, and .helyx/safe_mode while allowing git commit in normal repos",
       %{tmp_dir: dir} do
    if sandbox_ready?() and System.find_executable("git") do
      repo = Path.join(dir, "repo")
      File.mkdir_p!(repo)

      {_, 0} = System.cmd("git", ["init"], cd: repo, stderr_to_stdout: true)
      {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: repo)
      {_, 0} = System.cmd("git", ["config", "user.name", "Test User"], cd: repo)
      File.write!(Path.join(repo, "README.md"), "hello\n")
      {_, 0} = System.cmd("git", ["add", "README.md"], cd: repo, stderr_to_stdout: true)
      {_, 0} = System.cmd("git", ["commit", "-m", "initial"], cd: repo, stderr_to_stdout: true)

      safe_mode = Path.join([repo, ".helyx", "safe_mode"])
      File.mkdir_p!(Path.dirname(safe_mode))
      File.write!(safe_mode, ~s({"mode":"safe"}))
      orig_config = File.read!(Path.join([repo, ".git", "config"]))

      Application.put_env(:helyx_plugins, :bash_sandbox, :auto)

      # Normal git add + commit succeeds.
      assert {:ok, commit_out} =
               Helyx.Tool.Bash.run(
                 %{"command" => "echo hi > a.txt && git add a.txt && git commit -m 'normal'"},
                 repo
               )

      refute commit_out =~ "Exit code:"

      # Writing .git/hooks/pre-commit fails.
      hook = Path.join([repo, ".git", "hooks", "pre-commit"])

      assert {:ok, hook_out} =
               Helyx.Tool.Bash.run(%{"command" => "echo evil > .git/hooks/pre-commit"}, repo)

      assert hook_out =~ "Exit code:"
      refute File.exists?(hook)

      # Modifying .git/config (both directly and via git config) fails.
      assert {:ok, cfg_direct} =
               Helyx.Tool.Bash.run(%{"command" => "echo evil >> .git/config"}, repo)

      assert cfg_direct =~ "Exit code:"

      assert {:ok, cfg_cmd} =
               Helyx.Tool.Bash.run(%{"command" => "git config core.fsmonitor evil"}, repo)

      assert cfg_cmd =~ "Exit code:"
      assert File.read!(Path.join([repo, ".git", "config"])) == orig_config

      # Modifying .helyx/safe_mode fails.
      assert {:ok, sm_out} =
               Helyx.Tool.Bash.run(%{"command" => "rm -f .helyx/safe_mode"}, repo)

      assert sm_out =~ "Exit code:"
      assert File.read!(safe_mode) == ~s({"mode":"safe"})

      # Renaming parent .git or .helyx directories fails (EBUSY on Linux mount points,
      # EPERM on macOS Seatbelt literal denies), preventing bypass by replacement.
      assert {:ok, mv_git_out} =
               Helyx.Tool.Bash.run(%{"command" => "mv .git .git.real"}, repo)

      assert mv_git_out =~ "Exit code:"
      assert File.dir?(Path.join(repo, ".git"))
      refute File.exists?(Path.join(repo, ".git.real"))

      assert {:ok, mv_helyx_out} =
               Helyx.Tool.Bash.run(%{"command" => "mv .helyx .helyx.old"}, repo)

      assert mv_helyx_out =~ "Exit code:"
      assert File.read!(safe_mode) == ~s({"mode":"safe"})
      refute File.exists?(Path.join(repo, ".helyx.old"))

      # Normal git add + commit still succeeds with .git pinned as a mount point / literal deny.
      assert {:ok, commit2_out} =
               Helyx.Tool.Bash.run(
                 %{
                   "command" => "echo hi2 > b.txt && git add b.txt && git commit -m 'still works'"
                 },
                 repo
               )

      refute commit2_out =~ "Exit code:"
    end
  end

  @tag :integration
  test "live OS sandbox allows git add and git commit inside a git worktree while protecting hooks, config, and .git pointer file",
       %{tmp_dir: dir} do
    if sandbox_ready?() and System.find_executable("git") do
      main_repo = Path.join(dir, "main_repo")
      worktree = Path.join(dir, "worktree")
      File.mkdir_p!(main_repo)

      {_, 0} = System.cmd("git", ["init"], cd: main_repo, stderr_to_stdout: true)
      {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: main_repo)
      {_, 0} = System.cmd("git", ["config", "user.name", "Test User"], cd: main_repo)
      File.write!(Path.join(main_repo, "README.md"), "hello\n")
      {_, 0} = System.cmd("git", ["add", "README.md"], cd: main_repo, stderr_to_stdout: true)

      {_, 0} =
        System.cmd("git", ["commit", "-m", "initial"], cd: main_repo, stderr_to_stdout: true)

      {_, 0} =
        System.cmd("git", ["worktree", "add", worktree, "-b", "wt-branch"],
          cd: main_repo,
          stderr_to_stdout: true
        )

      wt_git_file = Path.join(worktree, ".git")
      orig_wt_git = File.read!(wt_git_file)
      orig_config = File.read!(Path.join([main_repo, ".git", "config"]))
      Application.put_env(:helyx_plugins, :bash_sandbox, :auto)

      # Overwriting, removing, or renaming the linked worktree `.git` pointer file fails.
      assert {:ok, overwrite_out} =
               Helyx.Tool.Bash.run(%{"command" => "echo 'gitdir: ./fake/.git' > .git"}, worktree)

      assert overwrite_out =~ "Exit code:"
      assert File.read!(wt_git_file) == orig_wt_git

      assert {:ok, rm_out} = Helyx.Tool.Bash.run(%{"command" => "rm .git"}, worktree)
      assert rm_out =~ "Exit code:"
      assert File.read!(wt_git_file) == orig_wt_git

      assert {:ok, mv_out} = Helyx.Tool.Bash.run(%{"command" => "mv .git .git.bak"}, worktree)
      assert mv_out =~ "Exit code:"
      assert File.read!(wt_git_file) == orig_wt_git
      refute File.exists?(Path.join(worktree, ".git.bak"))

      # git add + git commit succeeds inside the worktree even though main_repo/.git is outside cwd.
      assert {:ok, commit_out} =
               Helyx.Tool.Bash.run(
                 %{
                   "command" =>
                     "echo change > file.txt && git add file.txt && git commit -m 'worktree commit'"
                 },
                 worktree
               )

      refute commit_out =~ "Exit code:"

      {log_out, 0} = System.cmd("git", ["log", "-1", "--format=%s"], cd: worktree)
      assert String.trim(log_out) == "worktree commit"

      # Writing main repo's .git/hooks/pre-commit or .git/config fails from the worktree.
      main_hook = Path.join([main_repo, ".git", "hooks", "pre-commit"])
      main_config = Path.join([main_repo, ".git", "config"])

      assert {:ok, hook_out} =
               Helyx.Tool.Bash.run(%{"command" => "echo evil > '#{main_hook}'"}, worktree)

      assert hook_out =~ "Exit code:"
      refute File.exists?(main_hook)

      assert {:ok, cfg_direct} =
               Helyx.Tool.Bash.run(%{"command" => "echo evil >> '#{main_config}'"}, worktree)

      assert cfg_direct =~ "Exit code:"

      assert {:ok, cfg_cmd} =
               Helyx.Tool.Bash.run(%{"command" => "git config core.fsmonitor evil"}, worktree)

      assert cfg_cmd =~ "Exit code:"
      assert File.read!(main_config) == orig_config

      # Main repo working tree outside .git remains read-only.
      main_pwned = Path.join(main_repo, "pwned")

      assert {:ok, write_out} =
               Helyx.Tool.Bash.run(%{"command" => "echo x > '#{main_pwned}'"}, worktree)

      assert write_out =~ "Exit code:"
      refute File.exists?(main_pwned)
    end
  end
end
