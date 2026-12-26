defmodule Helyx.Hook.PathBoundaryTest do
  # Not async: one test verifies `:helyx_plugins` application env fallback.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.Hook.PathBoundary
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Sessions

  @moduletag :tmp_dir

  @base_call %{session_id: "s", turn_id: "t", call_id: "c"}

  setup do
    on_exit(fn -> Application.delete_env(:helyx_plugins, :path_boundary_hook) end)
  end

  defp call(tool, arguments, cwd, provider \\ nil),
    do: Map.merge(@base_call, %{tool: tool, provider: provider, arguments: arguments, cwd: cwd})

  describe "boundary evaluation" do
    test "allows inside cwd, rejects escapes via .., prefix, symlinks, link/.., and invalid paths",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      sibling = Path.join(dir, "repo_evil")
      shared = Path.join(dir, "shared")
      outside_sub = Path.join(sibling, "sub")
      File.mkdir_p!(Path.join(repo, "sub"))
      File.mkdir_p!(outside_sub)
      File.mkdir_p!(shared)

      cwd_link = Path.join(dir, "repo_link")
      File.ln_s!(repo, cwd_link)

      escape_link = Path.join(repo, "escape_link")
      File.ln_s!(outside_sub, escape_link)

      shared_link = Path.join(repo, "shared_link")
      File.ln_s!(shared, shared_link)

      loop_a = Path.join(repo, "loop_a")
      loop_b = Path.join(repo, "loop_b")
      File.ln_s!(loop_b, loop_a)
      File.ln_s!(loop_a, loop_b)

      # Inside cwd (relative, nested, absolute, symlinked cwd, and non-path bash command).
      for {label, args, cwd} <- [
            {"relative", %{"path" => "file.ex"}, repo},
            {"tilde-prefixed filename", %{"path" => "~$doc.txt"}, repo},
            {"normalized inside", %{"path" => "sub/../new_file.ex"}, repo},
            {"absolute nested", %{"path" => Path.join(repo, "nested/deep/file.ex")}, repo},
            {"symlinked cwd", %{"path" => Path.join(cwd_link, "ok.ex")}, repo},
            {"file_path", %{"file_path" => "sub/a.ex"}, repo},
            {"filePath", %{"filePath" => "sub/b.ex"}, repo},
            {"notebook_path", %{"notebook_path" => "nb.ipynb"}, repo},
            {"workdir", %{"workdir" => "sub"}, repo},
            {"bash without workdir", %{"command" => "ls /etc"}, repo}
          ] do
        assert PathBoundary.decide(call("write", args, cwd), outside: :deny) == :allow, label
      end

      # Escapes denied unconditionally (including under :full_access).
      for {label, args} <- [
            {"parent traversal", %{"path" => "../outside.txt"}},
            {"sibling prefix", %{"path" => Path.join(sibling, "pwn.txt")}},
            {"symlink escape", %{"path" => Path.join(escape_link, "pwn.txt")}},
            {"symlink then parent", %{"path" => "escape_link/../pwn.txt"}},
            {"file_path escape", %{"file_path" => "../other.ex"}},
            {"notebook_path escape", %{"notebook_path" => Path.join(sibling, "nb.ipynb")}},
            {"workdir escape", %{"workdir" => "/tmp"}},
            {"mixed inside and outside", %{"path" => "ok.ex", "workdir" => sibling}}
          ] do
        assert {:deny, _} = PathBoundary.decide(call("write", args, repo), outside: :deny), label

        assert {:deny, _} =
                 PathBoundary.decide(call("write", args, repo), [outside: :deny], :full_access),
               "#{label} under full_access"
      end

      # NUL bytes and symlink loops always deny, even under :full_access or after an outside path.
      for {label, args} <- [
            {"nul byte", %{"path" => "good\0bad.txt"}},
            {"symlink loop", %{"path" => Path.join(loop_a, "x")}},
            {"outside then loop", %{"path" => sibling, "file_path" => Path.join(loop_a, "x")}}
          ] do
        assert {:deny, _} =
                 PathBoundary.decide(call("write", args, repo), [outside: :ask], :full_access),
               label
      end

      # Missing cwd fails closed when root is :cwd; explicit root allows absolute paths inside root
      # but treats relative paths without cwd as outside.
      assert {:deny, _} =
               PathBoundary.decide(call("write", %{"path" => "a.ex"}, nil), outside: :deny)

      assert {:deny, _} =
               PathBoundary.decide(call("write", %{"path" => Path.join(repo, "a.ex")}, nil),
                 outside: :deny
               )

      assert PathBoundary.decide(call("write", %{"path" => Path.join(repo, "a.ex")}, nil),
               root: repo,
               outside: :deny
             ) == :allow

      assert {:deny, _} =
               PathBoundary.decide(call("write", %{"path" => "a.ex"}, nil),
                 root: repo,
                 outside: :deny
               )

      # allow_paths admits both direct paths and symlinks resolving into allow_paths.
      allow_cfg = [outside: :deny, allow_paths: [shared]]

      assert PathBoundary.decide(
               call("write", %{"path" => Path.join(shared, "ok.txt")}, repo),
               allow_cfg
             ) == :allow

      assert PathBoundary.decide(
               call("write", %{"path" => Path.join(shared_link, "ok.txt")}, repo),
               allow_cfg
             ) == :allow

      assert {:deny, _} =
               PathBoundary.decide(
                 call("write", %{"path" => Path.join(sibling, "no.txt")}, repo),
                 allow_cfg
               )

      # Explicit root overrides :cwd while still expanding relative paths against call.cwd.
      sub = Path.join(repo, "sub")
      root_cfg = [root: repo, outside: :deny]
      assert PathBoundary.decide(call("write", %{"path" => "../ok.ex"}, sub), root_cfg) == :allow

      assert {:deny, _} =
               PathBoundary.decide(call("write", %{"path" => "../../no.ex"}, sub), root_cfg)

      assert {:deny, _} =
               PathBoundary.decide(call("write", %{"path" => "file.ex"}, sibling), root_cfg)
    end

    test "handles provider calls fail-closed, exempt_tools, custom path_keys, and outside modes",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      outside = Path.join(dir, "outside.txt")
      File.mkdir_p!(repo)

      # Default exempt tools skip boundary check for Helyx tools only.
      for tool <- ["read", "find", "grep"] do
        assert PathBoundary.decide(call(tool, %{"path" => outside}, repo), outside: :deny) ==
                 :allow,
               tool
      end

      # Provider-owned calls: never exempt by bare name, check nested changes[].path and
      # changes[].kind.move_path, and fail closed when no verifiable file paths exist
      # (including shell commands with an in-root workdir).
      for {label, tool, args, provider} <- [
            {"provider read", "read", %{"path" => outside}, "codex"},
            {"codex fileChange outside", "fileChange", %{"changes" => [%{"path" => outside}]},
             "codex"},
            {"codex fileChange move outside", "fileChange",
             %{
               "changes" => [
                 %{
                   "path" => Path.join(repo, "a.ex"),
                   "kind" => %{"type" => "update", "move_path" => outside}
                 }
               ]
             }, "codex"},
            {"codex fileChange bad move_path", "fileChange",
             %{
               "changes" => [
                 %{
                   "path" => Path.join(repo, "a.ex"),
                   "kind" => %{"type" => "update", "move_path" => 123}
                 }
               ]
             }, "codex"},
            {"codex fileChange empty", "fileChange", %{"changes" => []}, "codex"},
            {"codex commandExecution", "commandExecution",
             %{"command" => "rm -rf ~", "cwd" => repo}, "codex"},
            {"opencode bash with in-root workdir", "bash",
             %{"command" => "rm -rf ~/x", "workdir" => "."}, "opencode"},
            {"claude Bash", "Bash", %{"command" => "rm -rf ~"}, "claude"}
          ] do
        assert {:deny, _} =
                 PathBoundary.decide(call(tool, args, repo, provider), outside: :deny),
               label

        assert_raise ArgumentError, fn ->
          PathBoundary.decide(call(tool, args, repo, provider), outside: :ask)
        end
      end

      # Provider fileChange with all nested paths (including in-root move_path) inside repo is allowed.
      inside_change = %{
        "changes" => [
          %{
            "path" => Path.join(repo, "a.ex"),
            "kind" => %{"type" => "update", "move_path" => "moved.ex"}
          },
          %{"path" => "b.ex", "kind" => %{"type" => "add", "move_path" => nil}}
        ]
      }

      assert PathBoundary.decide(call("fileChange", inside_change, repo, "codex"), outside: :deny) ==
               :allow

      # Custom tools and custom path_keys.
      custom_cfg = [outside: :deny, path_keys: ["target_dir", "path"]]

      assert {:deny, _} =
               PathBoundary.decide(call("deploy", %{"target_dir" => dir}, repo), custom_cfg)

      assert PathBoundary.decide(call("deploy", %{"target_dir" => "sub"}, repo), custom_cfg) ==
               :allow

      # outside: :allow disables enforcement; outside: :ask allows under :full_access.
      assert PathBoundary.decide(call("write", %{"path" => outside}, repo), outside: :allow) ==
               :allow

      assert PathBoundary.decide(call("Bash", %{"command" => "ls"}, repo, "claude"),
               outside: :allow
             ) == :allow

      assert {:allow, _} =
               PathBoundary.decide(
                 call("write", %{"path" => outside}, repo),
                 [outside: :ask],
                 :full_access
               )

      assert_raise ArgumentError, fn ->
        PathBoundary.decide(call("write", %{"path" => outside}, repo), outside: :ask)
      end
    end

    test "invalid config fails closed with ArgumentError", %{tmp_dir: dir} do
      for {label, env} <- [
            {"non-keyword", :bad},
            {"unknown key", [unknown: true]},
            {"duplicate key", [outside: :ask, outside: :deny]},
            {"relative root", [root: "relative/path"]},
            {"empty root", [root: ""]},
            {"nul root", [root: "/bad\0root"]},
            {"bad outside", [outside: :maybe]},
            {"non-list allow_paths", [allow_paths: "/not-a-list"]},
            {"empty allow_paths item", [allow_paths: [""]]},
            {"improper allow_paths", [allow_paths: ["/ok" | :improper]]},
            {"atom exempt_tools", [exempt_tools: [:read]]},
            {"empty path_keys", [path_keys: [""]]},
            {"zero limit_ms", [limit_ms: 0]}
          ] do
        assert_raise ArgumentError, fn ->
          try do
            PathBoundary.decide(call("write", %{}, dir), env)
            flunk("expected ArgumentError for invalid config case: #{label}")
          rescue
            e in ArgumentError -> reraise e, __STACKTRACE__
          end
        end
      end
    end
  end

  describe "live session lifecycle" do
    test "honors Core plugin_config over app env, shows destination in large prompts, and handles allow/deny/full_access",
         %{tmp_dir: dir} do
      repo = Path.join(dir, "repo")
      allowed_extra = Path.join(dir, "extra")
      outside = Path.join(dir, "outside.txt")
      File.mkdir_p!(repo)
      File.mkdir_p!(allowed_extra)

      # Set app env to :deny to verify Core's plugin_config takes precedence on core_cfg,
      # while core_env (no plugin_config) falls back to app env :deny.
      Application.put_env(:helyx_plugins, :path_boundary_hook, outside: :deny)

      core_env = :"path_boundary_env_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Helyx.Core, name: core_env, plugins: [Fake, Helyx.Tool.Write, PathBoundary]}
      )

      m_env = "pb_env_#{System.unique_integer([:positive])}"

      tc_env = %ToolCall{
        id: "e1",
        name: "write",
        arguments: %{"path" => outside, "content" => "no"}
      }

      :ok = Fake.script(core_env, m_env, [[tc_env], ["Done."]])

      {:ok, s_env} =
        Session.start(core_env, model: "fake/#{m_env}", cwd: repo, permission_mode: :full_access)

      {:ok, _snap, ref_env} = Session.subscribe(s_env, answers: true)
      :ok = Session.prompt(s_env, "write via app env")
      events_env = collect_until(:turn_end)
      Process.demonitor(ref_env, [:flush])
      :ok = Sessions.stop(s_env)

      [%{message: msg_env}] = of_type(events_env, :tool_execution_end)
      assert msg_env.is_error
      refute File.exists?(outside)

      # Core with non-default plugin_config (overrides app env :deny with :ask + allow_paths).
      core = :"path_boundary_cfg_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Helyx.Core,
         name: core,
         plugins: [Fake, Helyx.Tool.Write, PathBoundary],
         plugin_config: %{path_boundary_hook: [outside: :ask, allow_paths: [allowed_extra]]}}
      )

      # 1. Path inside allow_paths succeeds silently without asking.
      extra_file = Path.join(allowed_extra, "ok.txt")
      m0 = "pb_extra_#{System.unique_integer([:positive])}"

      tc0 = %ToolCall{
        id: "w0",
        name: "write",
        arguments: %{"path" => extra_file, "content" => "ok"}
      }

      :ok = Fake.script(core, m0, [[tc0], ["Done."]])

      {:ok, s0} =
        Session.start(core, model: "fake/#{m0}", cwd: repo, permission_mode: :supervised)

      {:ok, _snap, ref0} = Session.subscribe(s0, answers: true)
      :ok = Session.prompt(s0, "write extra")
      events0 = collect_until(:turn_end)
      Process.demonitor(ref0, [:flush])
      :ok = Sessions.stop(s0)
      assert of_type(events0, :ask) == []
      assert File.read!(extra_file) == "ok"

      # 2. Large (>16KB) write outside boundary: arguments are cut, but approval text STILL names
      # the outside destination; denying blocks the write.
      big_body = String.duplicate("x", 17_000)
      m1 = "pb_deny_#{System.unique_integer([:positive])}"

      tc1 = %ToolCall{
        id: "w1",
        name: "write",
        arguments: %{"content" => big_body, "path" => outside}
      }

      :ok = Fake.script(core, m1, [[tc1], ["Done."]])

      {:ok, s1} =
        Session.start(core, model: "fake/#{m1}", cwd: repo, permission_mode: :auto_accept_edits)

      {:ok, _snap, ref1} = Session.subscribe(s1, answers: true)
      :ok = Session.prompt(s1, "write outside")

      assert_receive {:helyx_event, %{type: :ask, data: %{ask_id: ask_id, request: req}}}, 2_000
      assert %{"kind" => "approval", "tool" => "write", "cut" => true, "text" => text} = req
      assert text =~ "outside boundary"
      assert text =~ Path.basename(outside)
      :ok = Session.answer(s1, ask_id, %{"decision" => "deny"})

      events1 = collect_until(:turn_end)
      Process.demonitor(ref1, [:flush])
      :ok = Sessions.stop(s1)

      [%{message: msg1}] = of_type(events1, :tool_execution_end)
      assert msg1.is_error
      refute File.exists?(outside)

      # 3. Approving the ask allows the write to proceed.
      m2 = "pb_allow_#{System.unique_integer([:positive])}"

      tc2 = %ToolCall{
        id: "w2",
        name: "write",
        arguments: %{"path" => outside, "content" => "yes"}
      }

      :ok = Fake.script(core, m2, [[tc2], ["Done."]])

      {:ok, s2} =
        Session.start(core, model: "fake/#{m2}", cwd: repo, permission_mode: :supervised)

      {:ok, _snap, ref2} = Session.subscribe(s2, answers: true)
      :ok = Session.prompt(s2, "write outside ok")

      assert_receive {:helyx_event, %{type: :ask, data: %{ask_id: ask_id2}}}, 2_000
      :ok = Session.answer(s2, ask_id2, %{"decision" => "allow"})

      events2 = collect_until(:turn_end)
      Process.demonitor(ref2, [:flush])
      :ok = Sessions.stop(s2)

      [%{message: msg2}] = of_type(events2, :tool_execution_end)
      refute msg2.is_error
      assert File.read!(outside) == "yes"

      # 4. :full_access session bypasses outside: :ask silently without prompting.
      outside2 = Path.join(dir, "outside2.txt")
      m3 = "pb_yolo_#{System.unique_integer([:positive])}"

      tc3 = %ToolCall{
        id: "w3",
        name: "write",
        arguments: %{"path" => outside2, "content" => "yolo"}
      }

      :ok = Fake.script(core, m3, [[tc3], ["Done."]])

      {:ok, s3} =
        Session.start(core, model: "fake/#{m3}", cwd: repo, permission_mode: :full_access)

      {:ok, _snap, ref3} = Session.subscribe(s3, answers: true)
      :ok = Session.prompt(s3, "write outside yolo")

      events3 = collect_until(:turn_end)
      Process.demonitor(ref3, [:flush])
      :ok = Sessions.stop(s3)

      assert of_type(events3, :ask) == []
      [%{message: msg3}] = of_type(events3, :tool_execution_end)
      refute msg3.is_error
      assert File.read!(outside2) == "yolo"
    end
  end
end
