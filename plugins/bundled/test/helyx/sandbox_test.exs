defmodule Helyx.SandboxTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.Sandbox

  @moduletag :tmp_dir

  @sensitive_dirs [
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
  ]

  @sensitive_files [
    ".netrc",
    ".npmrc",
    ".git-credentials",
    ".pgpass",
    ".cargo/credentials.toml",
    ".config/git/credentials",
    ".pypirc"
  ]

  describe "seatbelt_profile/2" do
    test "write allowlist, symlink dedup, escaping, network, and NUL validation",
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

      for expected <- [
            "(version 1)",
            "(allow default)",
            "(deny file-write*)",
            ~s[(subpath "#{repo}")],
            ~s[(subpath "#{extra}")],
            ~s[(subpath "/tmp")],
            ~s[(subpath "/private/tmp")],
            ~s[(subpath "/var/folders")],
            ~s[(subpath "/private/var/folders")],
            ~s[(literal "/dev/null")],
            ~s[(literal "/dev/tty")],
            ~s[(subpath "/dev/fd")]
          ] do
        assert profile =~ expected
      end

      refute profile =~ ~s[(subpath "#{work}")]
      refute profile =~ "(deny network*)"

      # Without explicit root, cwd is write_root.
      assert {:ok, cwd_profile} = Sandbox.seatbelt_profile(work, home: nil, tmpdir: nil)
      assert cwd_profile =~ ~s[(subpath "#{work}")]

      # default_root does not widen writes or suppress sensitive denies when cwd is ~/.ssh.
      ssh = Path.join(home, ".ssh")

      assert {:ok, default_root_profile} =
               Sandbox.seatbelt_profile(ssh, default_root: repo, home: home, tmpdir: nil)

      assert default_root_profile =~ ~s[(subpath "#{repo}")]
      assert default_root_profile =~ "(deny file-read-data\n  (subpath \"#{ssh}\")"
      assert default_root_profile =~ "(deny file-write*\n  (subpath \"#{ssh}\")"

      # Symlinked roots include both expanded and realpath, deduplicated.
      real = Path.join(dir, "real_repo")
      link = Path.join(dir, "link_repo")
      File.mkdir_p!(real)
      File.ln_s!(real, link)

      assert {:ok, sym_profile} =
               Sandbox.seatbelt_profile(link, repo_root: link, home: nil, tmpdir: nil)

      assert sym_profile =~ ~s[(subpath "#{link}")]
      assert length(Regex.scan(~r/\(subpath "#{Regex.escape(real)}"\)/, sym_profile)) == 1

      # Escapes quotes/backslashes, adds (deny network*) only when network: false, rejects NUL.
      tricky = ~S|/tmp/dir with "quotes" and \slash|

      assert {:ok, esc_profile} =
               Sandbox.seatbelt_profile(tricky,
                 repo_root: tricky,
                 home: nil,
                 tmpdir: nil,
                 network: false
               )

      assert esc_profile =~ ~S|(subpath "/tmp/dir with \"quotes\" and \\slash")|
      assert esc_profile =~ "(deny network*)"

      assert {:error, msg1} = Sandbox.seatbelt_profile("/tmp/bad" <> <<0>> <> "dir", home: nil)
      assert msg1 =~ "NUL"

      assert {:error, msg2} =
               Sandbox.seatbelt_profile("/tmp/ok", repo_root: "/tmp/bad" <> <<0>>, home: nil)

      assert msg2 =~ "NUL"
    end

    test "denies sensitive credentials after allow file-write* and respects ancestor vs sibling paths",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      work = Path.join(dir, "work")

      assert {:ok, profile} =
               Sandbox.seatbelt_profile(work, repo_root: home, home: home, tmpdir: nil)

      {allow_pos, _} = :binary.match(profile, "(allow file-write*\n")
      {deny_read_pos, _} = :binary.match(profile, "(deny file-read-data\n")
      {deny_write_pos, _} = :binary.match(profile, "(deny file-write*\n")
      assert allow_pos < deny_read_pos
      assert allow_pos < deny_write_pos

      for rel <- @sensitive_dirs, do: assert(profile =~ ~s[(subpath "#{Path.join(home, rel)}")])
      for rel <- @sensitive_files, do: assert(profile =~ ~s[(literal "#{Path.join(home, rel)}")])

      # Ancestor ~/.helyx is denied BEFORE re-allowing worktree root;
      # sibling ~/.ssh2 still denies ~/.ssh; explicit repo_root == ~/.helyx + nested extra_read keeps ~/.helyx readable.
      helyx = Path.join(home, ".helyx")
      wt = Path.join([helyx, "worktrees", "wt1"])
      assert {:ok, wt_profile} = Sandbox.seatbelt_profile(wt, repo_root: wt, home: home)
      {deny_helyx_pos, _} = :binary.match(wt_profile, ~s[(subpath "#{helyx}")])
      {allow_wt_r, _} = :binary.match(wt_profile, "(allow file-read-data\n  (subpath \"#{wt}\")")
      {allow_wt_w, _} = :binary.match(wt_profile, "(allow file-write*\n  (subpath \"#{wt}\")")
      assert deny_helyx_pos < allow_wt_r
      assert allow_wt_r < allow_wt_w
      assert wt_profile =~ ~s[(subpath "#{Path.join(home, ".ssh")}")]

      helyx_logs = Path.join(helyx, "logs")

      assert {:ok, explicit_helyx} =
               Sandbox.seatbelt_profile(helyx,
                 repo_root: helyx,
                 extra_read: [helyx_logs],
                 home: home
               )

      assert length(Regex.scan(~r/\(subpath "#{Regex.escape(helyx)}"\)/, explicit_helyx)) == 1
      assert explicit_helyx =~ "(allow file-write*\n  (subpath \"#{helyx}\")"

      # $HOME root + exact extra_read on ~/.claude keeps deny file-write* on ~/.claude while allowing read.
      claude = Path.join(home, ".claude")

      assert {:ok, exact_extra_read} =
               Sandbox.seatbelt_profile(home,
                 repo_root: home,
                 extra_read: [claude],
                 home: home,
                 tmpdir: nil
               )

      {allow_home_exact, _} =
        :binary.match(exact_extra_read, "(allow file-write*\n  (subpath \"#{home}\")")

      [deny_claude_write_block] =
        Regex.scan(~r/\(deny file-write\*\n(?:  [^\n]+\n)*  [^\n]+\)/, exact_extra_read)
        |> Enum.map(&hd/1)
        |> Enum.filter(&(&1 =~ ~s[(subpath "#{claude}")]))

      {deny_claude_exact_w, _} = :binary.match(exact_extra_read, deny_claude_write_block)

      {allow_claude_exact_r, _} =
        :binary.match(exact_extra_read, "(allow file-read-data\n  (subpath \"#{claude}\")")

      assert allow_home_exact < deny_claude_exact_w
      assert deny_claude_exact_w < allow_claude_exact_r
      refute exact_extra_read =~ "(allow file-write*\n  (subpath \"#{claude}\")"

      # $HOME root + nested extra_read inside ~/.claude denies ~/.claude read+write
      # after $HOME, then re-allows only skills read.
      skills = Path.join(claude, "skills")

      assert {:ok, home_extra_profile} =
               Sandbox.seatbelt_profile(home,
                 repo_root: home,
                 extra_read: [skills],
                 home: home,
                 tmpdir: nil
               )

      {allow_home_w, _} =
        :binary.match(home_extra_profile, "(allow file-write*\n  (subpath \"#{home}\")")

      {deny_claude_w, _} = :binary.match(home_extra_profile, ~s[(subpath "#{claude}")])

      {allow_skills_r, _} =
        :binary.match(home_extra_profile, "(allow file-read-data\n  (subpath \"#{skills}\")")

      assert allow_home_w < deny_claude_w
      assert deny_claude_w < allow_skills_r
      refute home_extra_profile =~ "(allow file-write*\n  (subpath \"#{skills}\")"

      ssh_sibling = Path.join(home, ".ssh2")

      assert {:ok, sibling_profile} =
               Sandbox.seatbelt_profile(ssh_sibling, repo_root: ssh_sibling, home: home)

      assert sibling_profile =~ ~s[(subpath "#{Path.join(home, ".ssh")}")]

      # When home is nil, no sensitive read denies are emitted.
      assert {:ok, no_home} = Sandbox.seatbelt_profile(work, repo_root: work, home: nil)
      refute no_home =~ "deny file-read-data"
    end

    test "protects .git/hooks and .git/config while allowing worktree git dirs",
         %{tmp_dir: dir} do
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

      assert elem(:binary.match(repo_profile, "(allow file-write*\n"), 0) <
               elem(:binary.match(repo_profile, "(deny file-write*\n"), 0)

      for base <- [link_repo, real_repo],
          pattern <- [
            ~s[(literal "#{Path.join(base, ".git")}")],
            ~s[(subpath "#{Path.join([base, ".git", "hooks"])}")],
            ~s[(literal "#{Path.join([base, ".git", "config"])}")]
          ] do
        assert repo_profile =~ pattern
      end

      # Linked worktree (via symlink and nested cwd): allows gitdir + commondir and protects hooks/config/.git file.
      %{main_git: main_git, wt_gitdir: wt_gitdir, worktree: worktree} =
        make_fake_worktree(dir, "wt1")

      link_worktree = Path.join(dir, "link_wt1")
      nested_cwd = Path.join([worktree, "a", "b"])
      File.mkdir_p!(nested_cwd)
      File.ln_s!(worktree, link_worktree)

      assert {:ok, wt_profile} =
               Sandbox.seatbelt_profile(link_worktree,
                 repo_root: link_worktree,
                 home: nil,
                 tmpdir: nil
               )

      assert elem(:binary.match(wt_profile, "(allow file-write*\n"), 0) <
               elem(:binary.match(wt_profile, "(deny file-write*\n"), 0)

      for git_dir <- [main_git, wt_gitdir] do
        assert wt_profile =~ ~s[(subpath "#{git_dir}")]
        assert wt_profile =~ ~s[(literal "#{git_dir}")]
        assert wt_profile =~ ~s[(subpath "#{Path.join(git_dir, "hooks")}")]
        assert wt_profile =~ ~s[(literal "#{Path.join(git_dir, "config")}")]
      end

      for path <- [Path.join(link_worktree, ".git"), Path.join(worktree, ".git")] do
        assert wt_profile =~ ~s[(literal "#{path}")]
      end

      assert {:ok, nested_profile} =
               Sandbox.seatbelt_profile(nested_cwd, repo_root: worktree, home: nil, tmpdir: nil)

      assert nested_profile =~ ~s[(subpath "#{wt_gitdir}")]
      assert nested_profile =~ ~s[(subpath "#{main_git}")]
    end
  end

  describe "bwrap_args/3" do
    test "base flags, write binds, TMPDIR, extra_read, network, host sockets, and option validation",
         %{tmp_dir: dir} do
      work = Path.join(dir, "work")
      extra_exists = Path.join(dir, "extra_ok")
      extra_missing = Path.join(dir, "extra_missing")
      missing_repo = Path.join(dir, "missing_repo")
      custom_tmp = Path.join(dir, "custom_tmp")
      bg_dir = Path.join(dir, "bg_dir")
      for d <- [work, extra_exists, custom_tmp, bg_dir], do: File.mkdir_p!(d)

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

      missing_read = Path.join(dir, "missing_read")
      missing_tmp = Path.join(dir, "missing_tmp")

      assert {:ok, args} =
               Sandbox.bwrap_args(["/bin/bash", "-c", "pwd"], work,
                 repo_root: missing_repo,
                 extra_write: [extra_exists, extra_missing],
                 extra_read: [bg_dir, missing_read, "/tmp", "/"],
                 home: nil,
                 tmpdir: custom_tmp,
                 network: false
               )

      assert Enum.take(args, 1 + length(Sandbox.bwrap_base_flags())) ==
               ["bwrap" | Sandbox.bwrap_base_flags()]

      assert "--unshare-net" in args
      refute "--unshare-pid" in args
      assert has_sequence?(args, ["--bind", extra_exists, extra_exists])
      assert has_sequence?(args, ["--bind", custom_tmp, custom_tmp])
      refute has_sequence?(args, ["--bind", missing_repo, missing_repo])
      refute has_sequence?(args, ["--bind", work, work])
      refute has_sequence?(args, ["--bind", extra_missing, extra_missing])
      refute has_sequence?(args, ["--bind", "/tmp", "/tmp"])
      refute has_sequence?(args, ["--ro-bind", missing_read, missing_read])

      assert sequence_index!(args, ["--tmpfs", "/tmp"]) <
               sequence_index!(args, ["--ro-bind", bg_dir, bg_dir])

      refute has_sequence?(args, ["--ro-bind", "/tmp", "/tmp"])
      assert Enum.take(args, -6) == ["--chdir", work, "--", "/bin/bash", "-c", "pwd"]

      assert {:ok, missing_tmp_args} =
               Sandbox.bwrap_args(["true"], work, home: nil, tmpdir: missing_tmp)

      refute has_sequence?(missing_tmp_args, ["--bind", missing_tmp, missing_tmp])

      # Default cwd bind + network allowed + /tmp TMPDIR skipped + host sockets masked.
      assert {:ok, cwd_args} =
               Sandbox.bwrap_args(["true"], work, home: nil, tmpdir: "/tmp")

      assert has_sequence?(cwd_args, ["--bind", work, work])
      refute "--unshare-net" in cwd_args
      refute has_sequence?(cwd_args, ["--bind", "/tmp", "/tmp"])

      assert "/run/dbus/system_bus_socket" in Sandbox.host_sockets()
      assert "/var/run/dbus/system_bus_socket" in Sandbox.host_sockets()
      if File.dir?("/run/user"), do: assert(has_sequence?(cwd_args, ["--tmpfs", "/run/user"]))

      for candidates <- [
            ["/run/docker.sock", "/var/run/docker.sock"],
            ["/run/dbus/system_bus_socket", "/var/run/dbus/system_bus_socket"]
          ],
          Enum.any?(candidates, &File.exists?/1) do
        masked = Enum.map(candidates, &count_sequences(cwd_args, ["--ro-bind", "/dev/null", &1]))
        assert Enum.sum(masked) == 1
      end

      if File.dir?("/tmp") do
        tmp_sub = Path.join("/tmp", "helyx_sandbox_tmpdir_#{System.unique_integer([:positive])}")
        File.mkdir_p!(tmp_sub)
        on_exit(fn -> File.rm_rf(tmp_sub) end)

        assert {:ok, sub_args} =
                 Sandbox.bwrap_args(["true"], work, repo_root: work, home: nil, tmpdir: tmp_sub)

        assert has_sequence?(sub_args, ["--bind", tmp_sub, tmp_sub])
      end

      # Invalid paths and options return errors.
      for {cwd_arg, opts, expected} <- [
            {dir <> <<0>>, [home: nil], "NUL"},
            {dir, [extra_write: [dir <> <<0>>], home: nil], "NUL"},
            {dir, [extra_write: "not-a-list"], ":extra_write"},
            {dir, [extra_read: "bad", home: nil], ":extra_read"}
          ] do
        assert {:error, msg} = Sandbox.bwrap_args(["true"], cwd_arg, opts)
        assert msg =~ expected
      end
    end

    test "ro-binds protected git paths after writable binds, allows worktrees, and skips escaping symlinks",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      sub = Path.join(repo, "nested")
      hooks = Path.join([repo, ".git", "hooks"])
      config = Path.join([repo, ".git", "config"])
      File.mkdir_p!(hooks)
      File.mkdir_p!(sub)
      File.write!(config, "[core]\n")

      assert {:ok, repo_args} =
               Sandbox.bwrap_args(["true"], sub, repo_root: repo, home: nil, tmpdir: nil)

      git_dir = Path.join(repo, ".git")
      bind_idx = sequence_index!(repo_args, ["--bind", repo, repo])
      git_pin_idx = sequence_index!(repo_args, ["--bind", git_dir, git_dir])

      assert bind_idx < git_pin_idx
      assert git_pin_idx < sequence_index!(repo_args, ["--ro-bind", hooks, hooks])
      assert git_pin_idx < sequence_index!(repo_args, ["--ro-bind", config, config])

      # Subdirectory write_root does NOT bind parent .git writable.
      assert {:ok, sub_root_args} =
               Sandbox.bwrap_args(["true"], sub, repo_root: sub, home: nil, tmpdir: nil)

      refute has_sequence?(sub_root_args, ["--bind", git_dir, git_dir])

      # Linked worktree: commondir + gitdir bound once, hooks/config/.git file ro-bound after.
      %{
        main_git: main_git,
        main_hooks: main_hooks,
        main_config: main_config,
        wt_gitdir: wt_gitdir,
        wt_config: wt_config,
        worktree: worktree,
        wt_git_file: wt_git_file
      } = make_fake_worktree(dir, "wt1")

      link_worktree = Path.join(dir, "link_wt1")
      File.ln_s!(worktree, link_worktree)

      assert {:ok, wt_args} =
               Sandbox.bwrap_args(["true"], link_worktree,
                 repo_root: link_worktree,
                 home: nil,
                 tmpdir: nil
               )

      assert count_sequences(wt_args, ["--bind", main_git, main_git]) == 1
      assert count_sequences(wt_args, ["--bind", wt_gitdir, wt_gitdir]) == 1
      assert count_sequences(wt_args, ["--ro-bind", wt_git_file, wt_git_file]) == 1

      last_bind =
        Enum.max([
          sequence_index!(wt_args, ["--bind", worktree, worktree]),
          sequence_index!(wt_args, ["--bind", main_git, main_git]),
          sequence_index!(wt_args, ["--bind", wt_gitdir, wt_gitdir])
        ])

      for protected <- [main_hooks, main_config, wt_config, wt_git_file] do
        assert last_bind < sequence_index!(wt_args, ["--ro-bind", protected, protected])
      end

      # Escaping symlinks at hooks/config are skipped.
      esc_repo = Path.join(dir, "esc_repo")
      outside_dir = Path.join(dir, "outside_hooks")
      outside_file = Path.join(dir, "outside_file")
      File.mkdir_p!(Path.join(esc_repo, ".git"))
      File.mkdir_p!(outside_dir)
      File.write!(outside_file, "x")
      File.ln_s!(outside_dir, Path.join([esc_repo, ".git", "hooks"]))
      File.ln_s!(outside_file, Path.join([esc_repo, ".git", "config"]))

      assert {:ok, esc_args} =
               Sandbox.bwrap_args(["true"], esc_repo, repo_root: esc_repo, home: nil, tmpdir: nil)

      refute has_sequence?(esc_args, ["--ro-bind", outside_dir, outside_dir])
      refute has_sequence?(esc_args, ["--ro-bind", outside_file, outside_file])
    end

    test "explicit write_root never widens to outside cwd, host paths, or outside git worktrees",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      inside = Path.join(repo, "sub")
      outside = Path.join(dir, "other")
      home = Path.join(dir, "home")
      ssh = Path.join(home, ".ssh")
      for d <- [inside, outside, ssh], do: File.mkdir_p!(d)

      for opt_key <- [:repo_root, :default_root] do
        for cwd_path <- [inside, outside, "/tmp"] do
          assert {:ok, args} =
                   Sandbox.bwrap_args(["true"], cwd_path, [
                     {opt_key, repo},
                     home: nil,
                     tmpdir: nil
                   ])

          assert has_sequence?(args, ["--bind", repo, repo])
          assert has_sequence?(args, ["--chdir", cwd_path])
          refute has_sequence?(args, ["--bind", cwd_path, cwd_path])
        end

        assert {:ok, ssh_args} =
                 Sandbox.bwrap_args(["true"], ssh, [{opt_key, repo}, home: home, tmpdir: nil])

        refute has_sequence?(ssh_args, ["--bind", ssh, ssh])
        assert has_sequence?(ssh_args, ["--tmpfs", ssh])

        if File.dir?("/run/user") do
          assert {:ok, ru_args} =
                   Sandbox.bwrap_args(["true"], "/run/user", [
                     {opt_key, repo},
                     home: nil,
                     tmpdir: nil
                   ])

          refute has_sequence?(ru_args, ["--bind", "/run/user", "/run/user"])
          assert has_sequence?(ru_args, ["--tmpfs", "/run/user"])
        end
      end

      # Outside linked worktree cwd must NOT grant write access to its git dirs in either backend.
      %{main_git: other_main_git, wt_gitdir: other_wt_gitdir, worktree: other_wt} =
        make_fake_worktree(dir, "other_wt")

      assert {:ok, bwrap_out} =
               Sandbox.bwrap_args(["true"], other_wt, default_root: repo, home: nil, tmpdir: nil)

      assert {:ok, sbpl_out} =
               Sandbox.seatbelt_profile(other_wt, default_root: repo, home: nil, tmpdir: nil)

      for forbidden <- [other_wt, other_main_git, other_wt_gitdir] do
        refute has_sequence?(bwrap_out, ["--bind", forbidden, forbidden])
        refute sbpl_out =~ ~s[(subpath "#{forbidden}")]
      end
    end

    test "masks existing sensitive home dirs/files and skips missing or ancestor paths",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      work = Path.join(dir, "work")
      File.mkdir_p!(work)

      present_dirs =
        Enum.map(@sensitive_dirs -- [".aws", ".gnupg", ".kube"], fn rel ->
          path = Path.join(home, rel)
          File.mkdir_p!(path)
          path
        end)

      present_files =
        Enum.map(@sensitive_files -- [".npmrc"], fn rel ->
          path = Path.join(home, rel)
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "secret\n")
          path
        end)

      assert {:ok, args} =
               Sandbox.bwrap_args(["true"], work, repo_root: work, home: home, tmpdir: nil)

      for d <- present_dirs, do: assert(has_sequence?(args, ["--tmpfs", d]))
      for f <- present_files, do: assert(has_sequence?(args, ["--ro-bind", "/dev/null", f]))
      refute has_sequence?(args, ["--tmpfs", Path.join(home, ".aws")])
      refute has_sequence?(args, ["--ro-bind", "/dev/null", Path.join(home, ".npmrc")])

      # Worktree under ~/.helyx/worktrees/wt1 masks ~/.helyx BEFORE binding wt1.
      helyx = Path.join(home, ".helyx")
      helyx_wt = Path.join([helyx, "worktrees", "wt1"])
      File.mkdir_p!(helyx_wt)

      assert {:ok, in_helyx} =
               Sandbox.bwrap_args(["true"], helyx_wt,
                 repo_root: helyx_wt,
                 home: home,
                 tmpdir: nil
               )

      assert count_sequences(in_helyx, ["--tmpfs", helyx]) == 1

      assert sequence_index!(in_helyx, ["--tmpfs", helyx]) <
               sequence_index!(in_helyx, ["--bind", helyx_wt, helyx_wt])

      # When ~/.helyx itself is in extra_write, ~/.helyx is not masked.
      assert {:ok, writable_helyx} =
               Sandbox.bwrap_args(["true"], helyx_wt,
                 repo_root: helyx_wt,
                 extra_write: [helyx],
                 home: home,
                 tmpdir: nil
               )

      refute has_sequence?(writable_helyx, ["--tmpfs", helyx])

      assert has_sequence?(in_helyx, ["--tmpfs", Path.join(home, ".ssh")])

      assert has_sequence?(in_helyx, [
               "--ro-bind",
               "/dev/null",
               Path.join(home, ".git-credentials")
             ])
    end

    test "ignores hostile .git files attempting to widen sandbox in both bwrap and seatbelt",
         %{tmp_dir: dir} do
      home = Path.join(dir, "home")
      ssh = Path.join(home, ".ssh")
      File.mkdir_p!(ssh)

      # 1: .git -> ~/.ssh, 2: .git -> HOME
      sub_ssh = Path.join(dir, "attack_ssh")
      File.mkdir_p!(sub_ssh)
      File.write!(Path.join(sub_ssh, ".git"), "gitdir: #{ssh}\n")

      sub_home = Path.join(dir, "attack_home")
      File.mkdir_p!(sub_home)
      File.write!(Path.join(sub_home, ".git"), "gitdir: #{home}\n")

      # 3: fake gitdir with hostile commondir -> HOME
      sub_common = Path.join(dir, "attack_common")
      fake_gitdir = Path.join([sub_common, "fake", "worktrees", "wt"])
      File.mkdir_p!(fake_gitdir)
      File.write!(Path.join(sub_common, ".git"), "gitdir: #{fake_gitdir}\n")
      File.write!(Path.join(fake_gitdir, "gitdir"), Path.join(sub_common, ".git") <> "\n")
      File.write!(Path.join(fake_gitdir, "commondir"), "#{home}\n")

      # 4: symlinked .git -> another real worktree's .git file
      %{main_git: other_main_git, wt_gitdir: other_wt_gitdir, wt_git_file: other_git_file} =
        make_fake_worktree(dir, "other_wt")

      sub_symlink = Path.join(dir, "attack_symlink")
      File.mkdir_p!(sub_symlink)
      File.ln_s!(other_git_file, Path.join(sub_symlink, ".git"))

      for {target_dir, forbidden_binds, check_ssh_mask?} <- [
            {sub_ssh, [ssh], true},
            {sub_home, [home], false},
            {sub_common, [home, fake_gitdir], false},
            {sub_symlink, [other_main_git, other_wt_gitdir], false}
          ] do
        assert {:ok, bwrap} =
                 Sandbox.bwrap_args(["true"], target_dir,
                   repo_root: target_dir,
                   home: home,
                   tmpdir: nil
                 )

        assert {:ok, sbpl} =
                 Sandbox.seatbelt_profile(target_dir,
                   repo_root: target_dir,
                   home: home,
                   tmpdir: nil
                 )

        for forbidden <- forbidden_binds do
          refute has_sequence?(bwrap, ["--bind", forbidden, forbidden])

          if check_ssh_mask? do
            assert has_sequence?(bwrap, ["--tmpfs", forbidden])
            assert sbpl =~ "(deny file-read-data\n  (subpath \"#{forbidden}\")"
            assert sbpl =~ "(deny file-write*\n  (subpath \"#{forbidden}\")"
          else
            refute sbpl =~ ~s[(subpath "#{forbidden}")]
          end
        end
      end

      # 5: forged symlink L -> c/worktrees/w inside root must not widen macOS write allow to parent of root.
      parent_dir = Path.join(dir, "forged_parent")
      proj = Path.join(parent_dir, "proj")
      forged_common = Path.join(proj, "c")
      forged_wt = Path.join([forged_common, "worktrees", "w"])
      nested = Path.join(proj, "nested")
      for d <- [forged_wt, nested], do: File.mkdir_p!(d)
      File.write!(Path.join(forged_common, "HEAD"), "ref: refs/heads/main\n")
      File.write!(Path.join(forged_wt, "gitdir"), Path.join(nested, ".git") <> "\n")
      File.ln_s!(forged_wt, Path.join(proj, "L"))
      File.write!(Path.join(nested, ".git"), "gitdir: #{Path.join(proj, "L")}\n")

      assert {:ok, forged_sbpl} =
               Sandbox.seatbelt_profile(nested, repo_root: proj, home: home, tmpdir: nil)

      refute forged_sbpl =~ ~s[(subpath "#{parent_dir}")]
    end
  end

  describe "wrap/3 dispatch, fallback, and fail-closed :required" do
    test "wraps on macOS, warns once on missing/failed bwrap or unsupported OS, and handles bypass/required/errors",
         %{tmp_dir: dir} do
      argv = ["/bin/bash", "-c", "echo hi"]

      # macOS dispatch
      assert {:ok, ["/usr/bin/sandbox-exec", "-p", profile, "--" | ^argv]} =
               Sandbox.wrap(argv, dir,
                 os: {:unix, :darwin},
                 sandbox_exec_exists?: true,
                 home: nil,
                 tmpdir: nil
               )

      assert profile =~ "(version 1)" and profile =~ ~s[(subpath "#{dir}")]

      # Warn once & fallback for missing bwrap, probe failure, and unsupported OS
      keys =
        for tag <- [:missing, :probe, :os],
            do: {__MODULE__, tag, System.unique_integer([:positive])}

      [warn_key, probe_key, os_key] = keys
      on_exit(fn -> Enum.each(keys, &:persistent_term.erase/1) end)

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

      assert capture_log(fn ->
               assert {:ok, ^argv} =
                        Sandbox.wrap(argv, dir,
                          os: {:unix, :linux},
                          bwrap_probe: fn -> {:unavailable, :missing} end,
                          warn_key: warn_key
                        )
             end) == ""

      assert capture_log(fn ->
               assert {:ok, ^argv} =
                        Sandbox.wrap(argv, dir,
                          os: {:unix, :linux},
                          bwrap_probe: fn ->
                            {:unavailable, {:probe_failed, 1, "proc restricted"}}
                          end,
                          warn_key: probe_key
                        )
             end) =~ "proc restricted"

      assert capture_log(fn ->
               assert {:ok, ^argv} = Sandbox.wrap(argv, dir, os: {:win32, :nt}, warn_key: os_key)
             end) =~ "unsupported OS"

      # Bypass when disabled or empty cwd
      for {cwd_arg, opts} <- [
            {dir, :off},
            {dir, [enabled: false]},
            {"", []},
            {"", :off},
            {"", [enabled: false]}
          ] do
        assert {:ok, ^argv} = Sandbox.wrap(argv, cwd_arg, opts)
      end

      # Fail closed on :required across all unavailable cases
      for {cwd_arg, opts, expected} <- [
            {"", :required, "working directory is empty"},
            {"", [required: true], "working directory is empty"},
            {dir, [required: true, os: {:unix, :darwin}, sandbox_exec_exists?: false],
             "sandbox-exec"},
            {dir,
             [
               required: true,
               os: {:unix, :linux},
               bwrap_probe: fn -> {:unavailable, :missing} end
             ], "bwrap not found"},
            {dir,
             [
               required: true,
               os: {:unix, :linux},
               bwrap_probe: fn -> {:unavailable, {:probe_failed, 1, "no userns"}} end
             ], "no userns"},
            {dir, [required: true, os: {:win32, :nt}], "unsupported OS"}
          ] do
        assert {:error, err} = Sandbox.wrap(argv, cwd_arg, opts)
        assert err =~ "sandbox required" and err =~ expected
      end

      # Invalid paths and options
      for {cwd_arg, opts, expected} <- [
            {dir <> <<0>>, [], "NUL"},
            {dir, [enabled: "false"], ":enabled"},
            {dir, [required: "true"], ":required"},
            {dir, :invalid_atom, "invalid sandbox options"}
          ] do
        assert {:error, msg} = Sandbox.wrap(argv, cwd_arg, opts)
        assert msg =~ expected
      end
    end
  end

  defp make_fake_worktree(dir, name) do
    main_git = Path.join([dir, "#{name}_main", ".git"])
    main_hooks = Path.join(main_git, "hooks")
    main_config = Path.join(main_git, "config")
    wt_gitdir = Path.join([main_git, "worktrees", name])
    wt_config = Path.join(wt_gitdir, "config")
    worktree = Path.join(dir, name)
    wt_git_file = Path.join(worktree, ".git")

    File.mkdir_p!(main_hooks)
    File.mkdir_p!(wt_gitdir)
    File.mkdir_p!(worktree)
    File.write!(Path.join(main_git, "HEAD"), "ref: refs/heads/main\n")
    File.write!(main_config, "[core]\n")
    File.write!(wt_config, "[core]\n")
    File.write!(wt_git_file, "gitdir: ../#{name}_main/.git/worktrees/#{name}\n")
    File.write!(Path.join(wt_gitdir, "gitdir"), wt_git_file <> "\n")
    File.write!(Path.join(wt_gitdir, "commondir"), "../..\n")

    %{
      main_git: main_git,
      main_hooks: main_hooks,
      main_config: main_config,
      wt_gitdir: wt_gitdir,
      wt_config: wt_config,
      worktree: worktree,
      wt_git_file: wt_git_file
    }
  end

  defp has_sequence?(list, sub), do: sequence_index(list, sub) != nil

  defp sequence_index!(list, sub) do
    idx = sequence_index(list, sub)
    assert is_integer(idx), "expected sequence #{inspect(sub)} in #{inspect(list)}"
    idx
  end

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

  defp init_git_repo(repo) do
    File.mkdir_p!(repo)
    {_, 0} = System.cmd("git", ["init"], cd: repo, stderr_to_stdout: true)
    {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: repo)
    {_, 0} = System.cmd("git", ["config", "user.name", "Test User"], cd: repo)
    File.write!(Path.join(repo, "README.md"), "hello\n")
    {_, 0} = System.cmd("git", ["add", "README.md"], cd: repo, stderr_to_stdout: true)
    {_, 0} = System.cmd("git", ["commit", "-m", "initial"], cd: repo, stderr_to_stdout: true)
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

  test "app config (:off, :required, malformed), write_root precedence, and HOME fallback",
       %{tmp_dir: dir} do
    argv = ["/bin/bash", "-c", "true"]

    for cfg <- [:off, [enabled: false]] do
      Application.put_env(:helyx_plugins, :bash_sandbox, cfg)
      assert {:ok, ^argv} = Sandbox.wrap(argv, dir)
    end

    Application.put_env(:helyx_plugins, :bash_sandbox, :required)
    assert {:error, "sandbox required: working directory is empty"} = Sandbox.wrap(argv, "")
    assert {:ok, ^argv} = Sandbox.wrap(argv, "", enabled: false)

    assert {:error, msg} =
             Sandbox.wrap(argv, dir,
               os: {:unix, :linux},
               bwrap_probe: fn -> {:unavailable, :missing} end
             )

    assert msg =~ "sandbox required: bwrap not found"

    Application.put_env(:helyx_plugins, :bash_sandbox, :typo)
    assert {:error, err} = Sandbox.wrap(argv, dir)
    assert err =~ "invalid :bash_sandbox config"
    assert {:error, bash_err} = Helyx.Tool.Bash.run(%{"command" => "true"}, dir)
    assert bash_err =~ "the command did not start: invalid :bash_sandbox config"
    Application.delete_env(:helyx_plugins, :bash_sandbox)

    # write_root precedence: repo_root > default_root > cwd.
    repo = Path.join(dir, "repo")
    default_root = Path.join(dir, "default_root")
    sub = Path.join(default_root, "sub")
    for d <- [repo, sub], do: File.mkdir_p!(d)

    assert {:ok, profile} =
             Sandbox.seatbelt_profile(sub, default_root: default_root, home: nil, tmpdir: nil)

    assert profile =~ ~s[(subpath "#{default_root}")]

    assert {:ok, repo_args} =
             Sandbox.bwrap_args(["true"], sub,
               repo_root: repo,
               default_root: default_root,
               home: nil,
               tmpdir: nil
             )

    assert ["--bind", repo, repo] in Enum.chunk_every(repo_args, 3, 1, :discard)
    refute ["--bind", default_root, default_root] in Enum.chunk_every(repo_args, 3, 1, :discard)

    # HOME unset/empty falls back to System.user_home/0.
    user_home = System.user_home()

    if is_binary(user_home) and user_home != "" do
      for home_val <- [nil, ""] do
        put_os_env("HOME", home_val)
        assert {:ok, home_prof} = Sandbox.seatbelt_profile(repo, repo_root: repo, tmpdir: nil)
        assert home_prof =~ ~s[(subpath "#{Path.join(user_home, ".ssh")}")]
      end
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
      File.mkdir_p!(work)
      File.mkdir_p!(outside)
      File.mkdir_p!(ssh_dir)
      File.write!(Path.join(ssh_dir, "id_rsa"), "TOP-SECRET-SSH-KEY\n")
      File.write!(Path.join(fake_home, ".netrc"), "machine api.example password top-secret\n")

      File.write!(
        Path.join(fake_home, ".git-credentials"),
        "https://user:ghp_secret@github.com\n"
      )

      put_os_env("HOME", fake_home)
      Application.put_env(:helyx_plugins, :bash_sandbox, :auto)

      assert {:ok, "ok\n"} =
               Helyx.Tool.Bash.run(%{"command" => "echo ok > inside.txt && cat inside.txt"}, work)

      assert File.read!(Path.join(work, "inside.txt")) == "ok\n"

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

      for {file, secret} <- [
            {"$HOME/.ssh/id_rsa", "TOP-SECRET-SSH-KEY"},
            {"$HOME/.netrc", "top-secret"},
            {"$HOME/.git-credentials", "ghp_secret"}
          ] do
        assert {:ok, out} = Helyx.Tool.Bash.run(%{"command" => ~s(cat "#{file}")}, work)
        refute out =~ secret
      end

      if :os.type() == {:unix, :linux} do
        host_secret = Path.join("/tmp", "helyx-host-secret-#{System.unique_integer([:positive])}")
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
        assert {:ok, "BG-OUTPUT\n"} = Helyx.Tool.Bash.run(%{"command" => "cat '#{bg_out}'"}, work)

        assert {:ok, ro_out} =
                 Helyx.Tool.Bash.run(%{"command" => "echo tamper >> '#{bg_out}'"}, work)

        assert ro_out =~ "Exit code:"
        assert File.read!(bg_out) == "BG-OUTPUT\n"

        for sock <- ["/run/docker.sock", "/run/dbus/system_bus_socket"], File.exists?(sock) do
          assert {:ok, out} = Helyx.Tool.Bash.run(%{"command" => "test -S #{sock}"}, work)
          assert out =~ "Exit code:"
        end
      end
    end
  end

  @tag :integration
  test "live OS sandbox protects .git/hooks and .git/config while allowing git commit in normal repos",
       %{tmp_dir: dir} do
    if sandbox_ready?() and System.find_executable("git") do
      repo = Path.join(dir, "repo")
      init_git_repo(repo)
      orig_config = File.read!(Path.join([repo, ".git", "config"]))
      Application.put_env(:helyx_plugins, :bash_sandbox, :auto)

      assert {:ok, commit_out} =
               Helyx.Tool.Bash.run(
                 %{"command" => "echo hi > a.txt && git add a.txt && git commit -m 'normal'"},
                 repo
               )

      refute commit_out =~ "Exit code:"

      for cmd <- [
            "echo evil > .git/hooks/pre-commit",
            "echo evil >> .git/config",
            "git config core.fsmonitor evil",
            "mv .git .git.real"
          ] do
        assert {:ok, out} = Helyx.Tool.Bash.run(%{"command" => cmd}, repo)
        assert out =~ "Exit code:", cmd
      end

      refute File.exists?(Path.join([repo, ".git", "hooks", "pre-commit"]))
      refute File.exists?(Path.join(repo, ".git.real"))
      assert File.read!(Path.join([repo, ".git", "config"])) == orig_config

      assert {:ok, commit2_out} =
               Helyx.Tool.Bash.run(
                 %{
                   "command" => "echo hi2 > b.txt && git add b.txt && git commit -m 'still works'"
                 },
                 repo
               )

      refute commit2_out =~ "Exit code:"

      # Main checkout protects worktrees from `git worktree prune`, both when the first worktree
      # is added concurrently after startup (.git/worktrees initially absent) and when it already exists.
      if :os.type() == {:unix, :linux} do
        fresh_repo = Path.join(dir, "fresh_main")
        init_git_repo(fresh_repo)
        refute File.exists?(Path.join([fresh_repo, ".git", "worktrees"]))

        fake_home = Path.join(dir, "main_home")
        wt_first = Path.join([fake_home, ".helyx", "worktrees", "first_wt"])
        File.mkdir_p!(Path.dirname(wt_first))
        put_os_env("HOME", fake_home)

        ready = Path.join(fresh_repo, "main_ready")
        go = Path.join(fresh_repo, "main_go")

        main_task =
          Task.async(fn ->
            Helyx.Test.Hands.fake()

            Helyx.Tool.Bash.run(
              %{
                "command" =>
                  "touch '#{ready}'; while [ ! -f '#{go}' ]; do sleep 0.02; done; git worktree prune"
              },
              fresh_repo
            )
          end)

        Enum.reduce_while(1..100, nil, fn _, _ ->
          if File.exists?(ready) do
            {:halt, :ok}
          else
            Process.sleep(20)
            {:cont, nil}
          end
        end)

        assert File.exists?(ready)

        {_, 0} =
          System.cmd("git", ["worktree", "add", wt_first, "-b", "first-wt"],
            cd: fresh_repo,
            stderr_to_stdout: true
          )

        File.write!(go, "go")
        assert {:ok, _} = Task.await(main_task, 10_000)
        assert {_, 0} = System.cmd("git", ["status"], cd: wt_first, stderr_to_stdout: true)

        # Now .git/worktrees exists at startup: pruning from main checkout still preserves wt_first.
        assert {:ok, _} = Helyx.Tool.Bash.run(%{"command" => "git worktree prune"}, fresh_repo)
        assert {_, 0} = System.cmd("git", ["status"], cd: wt_first, stderr_to_stdout: true)

        # Fresh repo without .git/worktrees rejects in-sandbox `git worktree add` (read-only tmpfs).
        ro_repo = Path.join(dir, "ro_wt_main")
        init_git_repo(ro_repo)
        refute File.exists?(Path.join([ro_repo, ".git", "worktrees"]))

        assert {:ok, add_out} =
                 Helyx.Tool.Bash.run(%{"command" => "git worktree add -b child child"}, ro_repo)

        assert add_out =~ "Exit code:"
      end
    end
  end

  @tag :integration
  test "live OS sandbox allows git add and git commit inside a git worktree under ~/.helyx while hiding ~/.helyx/sessions and protecting hooks/config/.git",
       %{tmp_dir: dir} do
    if sandbox_ready?() and System.find_executable("git") do
      fake_home = Path.join(dir, "fake_home")
      helyx_dir = Path.join(fake_home, ".helyx")
      sessions_dir = Path.join(helyx_dir, "sessions")
      main_repo = Path.join(dir, "main_repo")
      worktree = Path.join([helyx_dir, "worktrees", "wt1"])
      File.mkdir_p!(sessions_dir)
      File.mkdir_p!(Path.dirname(worktree))
      server_json = Path.join(sessions_dir, "server.json")
      File.write!(server_json, ~s({"token":"SUPER-SECRET-TOKEN"}\n))
      put_os_env("HOME", fake_home)

      init_git_repo(main_repo)

      {_, 0} =
        System.cmd("git", ["worktree", "add", worktree, "-b", "wt-branch"],
          cd: main_repo,
          stderr_to_stdout: true
        )

      wt_git_file = Path.join(worktree, ".git")
      orig_wt_git = File.read!(wt_git_file)
      orig_config = File.read!(Path.join([main_repo, ".git", "config"]))
      main_hook = Path.join([main_repo, ".git", "hooks", "pre-commit"])
      main_config = Path.join([main_repo, ".git", "config"])
      main_pwned = Path.join(main_repo, "pwned")
      Application.put_env(:helyx_plugins, :bash_sandbox, :auto)

      assert {:ok, secret_out} =
               Helyx.Tool.Bash.run(%{"command" => "cat '#{server_json}'"}, worktree)

      assert secret_out =~ "Exit code:"
      refute secret_out =~ "SUPER-SECRET-TOKEN"

      for cmd <- [
            "echo 'gitdir: ./fake/.git' > .git",
            "rm .git",
            "mv .git .git.bak",
            "echo evil > '#{main_hook}'",
            "echo evil >> '#{main_config}'",
            "git config core.fsmonitor evil",
            "echo x > '#{main_pwned}'"
          ] do
        assert {:ok, out} = Helyx.Tool.Bash.run(%{"command" => cmd}, worktree)
        assert out =~ "Exit code:", cmd
      end

      assert File.read!(wt_git_file) == orig_wt_git
      assert File.read!(main_config) == orig_config
      refute File.exists?(Path.join(worktree, ".git.bak"))
      refute File.exists?(main_hook)
      refute File.exists?(main_pwned)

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

      # Sibling worktree survives `git worktree prune` inside sandbox; subfolder root still commits and hides sessions/.
      worktree2 = Path.join([helyx_dir, "worktrees", "wt2"])

      {_, 0} =
        System.cmd("git", ["worktree", "add", worktree2, "-b", "wt-branch-2"],
          cd: main_repo,
          stderr_to_stdout: true
        )

      assert {:ok, _prune_out} =
               Helyx.Tool.Bash.run(%{"command" => "git worktree prune"}, worktree)

      assert {_, 0} = System.cmd("git", ["status"], cd: worktree2, stderr_to_stdout: true)

      # Sibling created CONCURRENTLY after the sandbox starts also survives `git worktree prune`.
      if :os.type() == {:unix, :linux} do
        worktree3 = Path.join([helyx_dir, "worktrees", "wt3"])
        ready_flag = Path.join(worktree, "sandbox_started")
        go_flag = Path.join(worktree, "proceed_prune")

        shell_task =
          Task.async(fn ->
            Helyx.Test.Hands.fake()

            Helyx.Tool.Bash.run(
              %{
                "command" =>
                  "touch '#{ready_flag}'; while [ ! -f '#{go_flag}' ]; do sleep 0.02; done; git worktree prune"
              },
              worktree
            )
          end)

        Enum.reduce_while(1..100, nil, fn _, _ ->
          if File.exists?(ready_flag) do
            {:halt, :ok}
          else
            Process.sleep(20)
            {:cont, nil}
          end
        end)

        assert File.exists?(ready_flag)

        {_, 0} =
          System.cmd("git", ["worktree", "add", worktree3, "-b", "wt-branch-3"],
            cd: main_repo,
            stderr_to_stdout: true
          )

        File.write!(go_flag, "go")
        assert {:ok, _out} = Task.await(shell_task, 10_000)
        assert {_, 0} = System.cmd("git", ["status"], cd: worktree3, stderr_to_stdout: true)
      end

      sub = Path.join(worktree, "sub")
      File.mkdir_p!(sub)
      File.write!(Path.join(worktree, "root_marker.txt"), "root-visible\n")

      assert {:ok, sub_out} =
               Helyx.Tool.Bash.run(
                 %{
                   "command" =>
                     "cat ../root_marker.txt && echo sub > s.txt && git add s.txt && git commit -m 'sub commit'"
                 },
                 sub
               )

      assert sub_out =~ "root-visible"
      refute sub_out =~ "Exit code:"

      assert {:ok, sub_secret} =
               Helyx.Tool.Bash.run(%{"command" => "cat '#{server_json}'"}, sub)

      assert sub_secret =~ "Exit code:"
      refute sub_secret =~ "SUPER-SECRET-TOKEN"

      # Symlinked worktree under ~/.helyx -> outside dir still hides ~/.helyx/sessions.
      ext_wt = Path.join(dir, "ext_wt")
      File.mkdir_p!(ext_wt)
      wt_link = Path.join(helyx_dir, "wtlink")
      File.ln_s!(ext_wt, wt_link)

      assert {:ok, link_secret} =
               Helyx.Tool.Bash.run(%{"command" => "cat '#{server_json}'"}, wt_link)

      assert link_secret =~ "Exit code:"
      refute link_secret =~ "SUPER-SECRET-TOKEN"

      # $HOME root + nested extra_read (~/.claude/skills) still hides ~/.claude/creds and blocks writes to ~/.claude.
      if :os.type() == {:unix, :linux} do
        claude_dir = Path.join(fake_home, ".claude")
        skills_dir = Path.join(claude_dir, "skills")
        File.mkdir_p!(skills_dir)
        File.write!(Path.join(claude_dir, "creds"), "CLAUDE-SECRET\n")
        File.write!(Path.join(skills_dir, "a.md"), "SKILL-OK\n")
        Application.put_env(:helyx_plugins, :bash_sandbox, extra_read: [skills_dir])

        assert {:ok, skill_out} =
                 Helyx.Tool.Bash.run(
                   %{"command" => "cat '#{Path.join(skills_dir, "a.md")}'"},
                   fake_home
                 )

        assert skill_out == "SKILL-OK\n"

        assert {:ok, creds_out} =
                 Helyx.Tool.Bash.run(
                   %{
                     "command" =>
                       "cat '#{Path.join(claude_dir, "creds")}' 2>&1; echo evil > '#{Path.join(claude_dir, "pwned")}'"
                   },
                   fake_home
                 )

        refute creds_out =~ "CLAUDE-SECRET"
        refute File.exists?(Path.join(claude_dir, "pwned"))

        # $HOME root + workdir inside masked ~/.helyx/worktrees/wt1 or git repo
        # ~/.password-store must NOT punch holes via .git binds.
        Application.put_env(:helyx_plugins, :bash_sandbox, :auto)

        assert {:ok, wt_hole_out} =
                 Helyx.Tool.Bash.run(
                   %{"command" => "git add -A && git commit -m x", "workdir" => worktree},
                   fake_home
                 )

        assert wt_hole_out =~ "Exit code:"
        assert File.exists?(Path.join(worktree, "file.txt"))

        pass_repo = Path.join(fake_home, ".password-store")
        init_git_repo(pass_repo)
        File.write!(Path.join(pass_repo, "secret.txt"), "PASS-STORE-SECRET\n")
        {_, 0} = System.cmd("git", ["add", "secret.txt"], cd: pass_repo)
        {_, 0} = System.cmd("git", ["commit", "-m", "secret"], cd: pass_repo)

        assert {:ok, pass_out} =
                 Helyx.Tool.Bash.run(
                   %{
                     "command" => "git show HEAD:secret.txt 2>&1; echo w > .git/pwn 2>&1",
                     "workdir" => pass_repo
                   },
                   fake_home
                 )

        refute pass_out =~ "PASS-STORE-SECRET"
        refute File.exists?(Path.join([pass_repo, ".git", "pwn"]))

        # Custom :worktree_root under ~/.helyx (e.g. ~/.helyx/checkouts) still
        # commits from subfolder and preserves siblings.
        custom_wt_root = Path.join(helyx_dir, "checkouts")
        cwt1 = Path.join(custom_wt_root, "cwt1")
        cwt2 = Path.join(custom_wt_root, "cwt2")
        File.mkdir_p!(custom_wt_root)

        {_, 0} =
          System.cmd("git", ["worktree", "add", cwt1, "-b", "cwt-1"],
            cd: main_repo,
            stderr_to_stdout: true
          )

        {_, 0} =
          System.cmd("git", ["worktree", "add", cwt2, "-b", "cwt-2"],
            cd: main_repo,
            stderr_to_stdout: true
          )

        csub = Path.join(cwt1, "sub")
        File.mkdir_p!(csub)

        prev_wt_root = Application.get_env(:helyx_plugins, :worktree_root)
        Application.put_env(:helyx_plugins, :worktree_root, custom_wt_root)
        Application.put_env(:helyx_plugins, :bash_sandbox, :auto)

        on_exit(fn ->
          if prev_wt_root == nil,
            do: Application.delete_env(:helyx_plugins, :worktree_root),
            else: Application.put_env(:helyx_plugins, :worktree_root, prev_wt_root)
        end)

        assert {:ok, cwt_out} =
                 Helyx.Tool.Bash.run(
                   %{"command" => "echo c > c.txt && git add c.txt && git commit -m 'custom wt'"},
                   csub
                 )

        refute cwt_out =~ "Exit code:"
        assert {:ok, _} = Helyx.Tool.Bash.run(%{"command" => "git worktree prune"}, csub)

        for survived <- [worktree, worktree2, cwt1, cwt2] do
          assert {_, 0} = System.cmd("git", ["status"], cd: survived, stderr_to_stdout: true)
        end

        # Resetting :worktree_root back to default and pruning from default worktree also preserves custom worktrees.
        Application.delete_env(:helyx_plugins, :worktree_root)
        assert {:ok, _} = Helyx.Tool.Bash.run(%{"command" => "git worktree prune"}, worktree)

        for survived <- [worktree, worktree2, cwt1, cwt2] do
          assert {_, 0} = System.cmd("git", ["status"], cd: survived, stderr_to_stdout: true)
        end

        assert {:ok, cwt_secret} =
                 Helyx.Tool.Bash.run(%{"command" => "cat '#{server_json}'"}, csub)

        assert cwt_secret =~ "Exit code:"
        refute cwt_secret =~ "SUPER-SECRET-TOKEN"
      end
    end
  end
end
