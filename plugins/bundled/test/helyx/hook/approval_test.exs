defmodule Helyx.Hook.ApprovalTest do
  # The approval gate (docs/features/approval-gate.md): rules, edit guard,
  # request bounds, and session ask lifecycle. Not async: `:approval_hook` is global.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.Hook.Approval
  alias Helyx.Message
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Sessions

  @moduletag :tmp_dir

  @base_call %{session_id: "s", turn_id: "t", call_id: "c"}
  @ask_raise "context/0 runs only in a tool call"
  @path_deny {:deny, "edit guard: path is outside the product repository"}
  @cwd_deny {:deny, "edit guard: the command runs outside the product repository"}
  @bash_deny {:deny, "edit guard: the command names a path outside the product repository"}
  @deny_prefix "the hook Helyx.Hook.Approval denied the call: "
  @fail_prefix "the hook Helyx.Hook.Approval failed: "

  setup do
    on_exit(fn -> Application.delete_env(:helyx_plugins, :approval_hook) end)
  end

  defp put_env(env), do: Application.put_env(:helyx_plugins, :approval_hook, env)
  defp clear_env, do: Application.delete_env(:helyx_plugins, :approval_hook)

  defp call(tool, provider \\ nil, arguments \\ %{"path" => "a.txt"}, cwd \\ "."),
    do: Map.merge(@base_call, %{tool: tool, provider: provider, arguments: arguments, cwd: cwd})

  defp decide(tool, args, cwd, env, provider \\ nil),
    do: Approval.decide(call(tool, provider, args, cwd), env)

  defp start_core(dir) do
    core = :"approval_#{System.unique_integer([:positive])}"
    start_supervised!({Helyx.Core, name: core, plugins: [Fake, Helyx.Tool.Read, Approval]})
    File.write!(Path.join(dir, "a.txt"), "the file\n")
    core
  end

  defp run(core, dir, subscribe_opts) do
    model = "approval_#{System.unique_integer([:positive])}"
    tool_call = %ToolCall{id: "r1", name: "read", arguments: %{"path" => "a.txt"}}
    :ok = Fake.script(core, model, [[tool_call], ["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
    {:ok, _snapshot, ref} = Session.subscribe(session, subscribe_opts)
    :ok = Session.prompt(session, "go")
    {session, ref}
  end

  defp finish_session({session, ref}) do
    events = collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)
    events
  end

  defp run_turn(core, dir, sub_opts \\ [answers: true]),
    do: core |> run(dir, sub_opts) |> finish_session()

  defp result(events) do
    [%{message: message}] = of_type(events, :tool_execution_end)
    {message.is_error, Message.text(message)}
  end

  describe "the rules" do
    test "rule matching, provider scoping, precedence, and default ask" do
      base = [rules: [[tool: "read", action: :allow], [tool: "bash", action: :deny]]]

      provider_env = [
        rules: [
          [tool: "fileChange", provider: "codex", action: :deny],
          [tool: "fileChange", provider: nil, action: :allow]
        ],
        default: :allow
      ]

      for {input, env, expected} <- [
            {call("read"), base, {:allow, "the rule for read allows the call"}},
            {call("bash"), base, {:deny, "the rule for bash denies the call"}},
            {call("write"), base ++ [default: :deny],
             {:deny, "no rule names write, and the default denies the call"}},
            {call("write"), base ++ [default: :allow],
             {:allow, "no rule names write, and the default allows the call"}},
            {call("fileChange", "codex"), provider_env,
             {:deny, "the rule for fileChange of codex denies the call"}},
            {call("fileChange"), provider_env,
             {:allow, "the rule for fileChange allows the call"}},
            {call("fileChange", "other"), provider_env,
             {:allow, "no rule names fileChange of other, and the default allows the call"}}
          ] do
        assert Approval.decide(input, env) == expected
      end

      # Deny wins over ask and allow regardless of rule ordering.
      all_actions = for action <- [:allow, :deny, :ask], do: [tool: "bash", action: action]

      for rules <- [all_actions, Enum.reverse(all_actions)] do
        assert match?({:deny, _}, Approval.decide(call("bash"), rules: rules))
      end

      # Ask wins over allow; nil, empty, and unmatched configs ask (raising outside a hook Task).
      unmatched = [rules: [[tool: "read", action: :allow]]]
      allow_ask = [rules: [[tool: "bash", action: :allow], [tool: "bash", action: :ask]]]

      for env <- [nil, [], unmatched, allow_ask] do
        assert_raise ArgumentError, @ask_raise, fn -> Approval.decide(call("bash"), env) end
      end
    end

    test "broken config raises with the path of its first bad value" do
      for {env, suffix} <- [
            {:bad, []},
            {[rules: [], rules: []], []},
            {[mode: :ask], []},
            {[rules: nil], [:rules]},
            {[rules: [[tool: "a", action: :allow] | :tail]], [:rules]},
            {[default: nil], [:default]},
            {[default: :maybe], [:default]},
            {[limit_ms: 0], [:limit_ms]},
            {[repo_root: "relative"], [:repo_root]},
            {[repo_root: nil], [:repo_root]},
            {[repo_root: "/r", bash_outside_repo: :allow], [:bash_outside_repo]},
            {[rules: [:bad]], [:rules, 0]},
            {[rules: [[tool: "a", action: :allow], [tool: "b"]]], [:rules, 1, :action]},
            {[rules: [[action: :allow]]], [:rules, 0, :tool]},
            {[rules: [[tool: nil, action: :allow]]], [:rules, 0, :tool]},
            {[rules: [[tool: "a", provider: 1, action: :allow]]], [:rules, 0, :provider]},
            {[rules: [[tool: "a", action: "allow"]]], [:rules, 0, :action]},
            {[rules: [[tool: "a", action: :allow, action: :deny]]], [:rules, 0]},
            {[rules: [[tool: "a", action: :allow, tools: ["b"]]]], [:rules, 0]}
          ] do
        msg = "its config :approval_hook is invalid: #{inspect([:approval_hook | suffix])}"
        assert_raise ArgumentError, msg, fn -> Approval.decide(call("read"), env) end
      end
    end
  end

  describe "the edit guard" do
    setup %{tmp_dir: dir} do
      root = Path.join(dir, "repo")
      File.mkdir_p!(Path.join(root, "lib"))
      outside = Path.join(dir, "bare")
      File.mkdir_p!(outside)
      %{root: root, outside: outside, env: [repo_root: root, default: :allow]}
    end

    test "allows in-repo, read-only, and unguarded calls; denies escapes and tilde paths",
         %{root: root, outside: outside, env: env} do
      out_file = Path.join(outside, "approval.ex")
      p_env = env ++ [rules: [[tool: "patch", provider: "x", action: :allow]]]

      for tool <- ["write", "edit"],
          path <- ["lib/a.ex", "./lib/../a.ex", Path.join(root, "b.ex")] do
        assert match?({:allow, _}, decide(tool, %{"path" => path}, root, env))
      end

      # Patch, explicit-allow provider tool, relative cwd, read-only tools, and unguarded configs.
      for {tool, args, cwd, test_env, provider} <- [
            {"patch", %{"file_path" => "c.ex"}, root, env, nil},
            {"patch", %{"file_path" => "c.ex"}, root, p_env, "x"},
            {"write", %{"path" => "a.ex"}, "lib", env, nil},
            {"read", %{"path" => out_file}, root, env, nil},
            {"find", %{"path" => out_file}, root, env, nil},
            {"grep", %{"path" => out_file}, root, env, nil},
            {"write", %{"path" => out_file}, ".", [default: :allow], nil}
          ] do
        assert match?({:allow, _}, decide(tool, args, cwd, test_env, provider))
      end

      # Traversal, absolute outside, and tilde paths are denied across path/file_path and codex.
      bad_paths = [
        out_file | ~w(../bare/x.ex lib/../../x.ex lib/../.. ~ ~/outside.txt ~root/outside.txt)
      ]

      for tool <- ~w(write edit), key <- ~w(path file_path), path <- bad_paths do
        assert decide(tool, %{key => path}, root, env) == @path_deny
      end

      assert decide("write", %{"path" => "../../x"}, "lib", env) == @path_deny
      assert decide("fileChange", %{"path" => out_file}, root, env, "codex") == @path_deny
    end

    test "symlinks: denies escaping targets and lexical Path.expand escapes, handles loops",
         %{root: root, outside: outside, env: env} do
      File.ln_s!(outside, Path.join(root, "out_link"))
      File.ln_s!(Path.join(outside, "file.ex"), Path.join(root, "file.ex"))
      File.ln_s!("lib", Path.join(root, "inner"))

      for path <- ~w(out_link/x.ex file.ex out_link/../x.ex) do
        assert decide("write", %{"path" => path}, root, env) == @path_deny
      end

      assert match?({:allow, _}, decide("write", %{"path" => "inner/x.ex"}, root, env))

      # Symlink deeper into repo where lexical Path.expand collapses out of repo_root.
      deep = Path.join(root, "a/b")
      File.mkdir_p!(deep)
      File.ln_s!(deep, Path.join(root, "link"))
      home = Path.expand("~")

      tilde_escape =
        if String.starts_with?(root, home <> "/"),
          do: ["~/" <> Path.relative_to(root, home) <> "/link/../../outside.txt"],
          else: []

      rel = ~w(link/../../outside.txt link/../../../outside.txt ~/repo/link/../../outside.txt)
      escapes = [Path.join(root, "link/../../outside.txt") | rel] ++ tilde_escape

      for path <- escapes do
        assert decide("write", %{"path" => path}, root, env) == @path_deny, "write #{path}"
        assert decide("edit", %{"path" => path}, root, env) == @path_deny, "edit #{path}"

        assert decide("bash", %{"command" => "ls", "workdir" => path}, root, env) == @cwd_deny,
               "bash workdir #{path}"
      end

      cmd = %{"command" => "cat link/../../outside.txt"}
      assert decide("bash", cmd, root, env ++ [bash_outside_repo: :deny]) == @bash_deny

      # Both realpath (repo/a/inside.txt) and Path.expand (repo/inside.txt) stay inside.
      assert match?({:allow, _}, decide("write", %{"path" => "link/../inside.txt"}, root, env))

      # Symlink loop terminates cleanly.
      File.ln_s!("loop_b", Path.join(root, "loop_a"))
      File.ln_s!("loop_a", Path.join(root, "loop_b"))
      assert {_, _} = decide("write", %{"path" => "loop_a"}, root, env)
    end

    test "provider-native tools and unsandboxed bash prompt under default: :allow",
         %{root: root, outside: outside, env: env} do
      secret = Path.join(outside, "secret.txt")

      for {tool, provider, args} <- [
            {"Bash", "claude-code", %{"command" => "rm -rf #{outside}"}},
            {"NotebookEdit", "claude-code", %{"notebook_path" => secret}},
            {"ExitPlanMode", "claude-code", %{}},
            {"commandExecution", "codex", %{"command" => "ls", "cwd" => "/"}},
            {"fileChange", "codex", %{"changes" => [%{"path" => secret}]}},
            {"bash", "opencode", %{"command" => "ls"}}
          ] do
        assert_raise ArgumentError, @ask_raise, fn -> decide(tool, args, root, env, provider) end
      end

      # Outside paths still deny for provider-native Write and explicit-allow provider bash.
      oc = "opencode"
      oc_rule = [tool: "bash", provider: oc, action: :allow]
      oc_env = env ++ [bash_outside_repo: :deny, rules: [oc_rule]]
      assert decide("Write", %{"file_path" => secret}, root, env, "claude-code") == @path_deny
      assert decide("bash", %{"command" => "cat #{secret}"}, root, oc_env, oc) == @bash_deny
      assert match?({:allow, _}, decide("bash", %{"command" => "ls lib"}, root, oc_env, oc))

      # Unsandboxed Helyx bash under default: :allow prompts unless explicitly allowed.
      prev_sandbox = Application.get_env(:helyx_plugins, :bash_sandbox)

      on_exit(fn ->
        if prev_sandbox == nil,
          do: Application.delete_env(:helyx_plugins, :bash_sandbox),
          else: Application.put_env(:helyx_plugins, :bash_sandbox, prev_sandbox)
      end)

      Application.put_env(:helyx_plugins, :bash_sandbox, :off)
      mix_test = %{"command" => "mix test"}
      allow_bash = env ++ [rules: [[tool: "bash", action: :allow]]]
      assert_raise ArgumentError, @ask_raise, fn -> decide("bash", mix_test, root, env) end
      assert match?({:allow, _}, decide("bash", mix_test, root, allow_bash))
    end

    test "bash cwd workdir and command guards", %{root: root, outside: outside, env: env} do
      bash_rule = [rules: [[tool: "bash", action: :allow]]]
      bash_allow = env ++ bash_rule

      for test_env <- [env, bash_rule ++ [repo_root: root]] do
        assert decide("bash", %{"command" => "ls"}, outside, test_env) == @cwd_deny
      end

      for tool <- ~w(bash shell), workdir <- ~w(../bare ~ ~/sub ~root/sub) do
        assert decide(tool, %{"command" => "ls", "workdir" => workdir}, root, env) == @cwd_deny
      end

      # Explicit allow rule keeps this path-parser check independent of host bwrap availability.
      for command <- [
            "ls lib",
            "mix test > out.txt 2>/dev/null",
            "cat lib/a.ex | wc -l",
            "curl -o/dev/null https://example.com",
            "curl -o#{root}/out.txt https://example.com",
            "curl -o./out.txt https://example.com",
            "gcc -Iinclude/foo main.c",
            "sed -es/foo/bar/ lib/a.ex",
            ~s(git commit -m"feat/foo"),
            "awk '{print $1}' lib/a.ex",
            "sed -n 's/$//p' lib/a.ex",
            "cat lib/{a,b}.ex"
          ] do
        assert match?({:allow, _}, decide("bash", %{"command" => command}, root, bash_allow)),
               command
      end

      deny_env = env ++ [bash_outside_repo: :deny]

      for command <- [
            "cd ..",
            "cd lib && cd ../..",
            "rm -rf #{outside}",
            "echo x > #{outside}/a",
            "cp a.ex --target=#{outside}",
            "mv a ~/b",
            "cat ~root/.bashrc",
            "echo $HOME",
            ~s(echo "$HOME/x"),
            ~s(echo "'$HOME'"),
            ~s(echo \\'$HOME),
            ~s(echo 'a\\'$HOME),
            "cat ${HOME}/x",
            "echo $(cat /etc/passwd)",
            "curl -o/etc/passwd https://example.com",
            "curl -o./../outside.txt https://example.com",
            "git -C#{outside} status",
            "gcc -I~/x main.c",
            "make -C../bare",
            "foo -9/etc/passwd",
            "foo -o:/etc/passwd",
            "cat\t/etc/passwd",
            "ls\n/etc/passwd",
            "ls\ncat /etc/passwd",
            "ls\r\ncat /etc/passwd",
            "cat</etc/passwd",
            "echo x>/etc/foo",
            "echo x>>../bare/a",
            "cat {/etc/passwd,}",
            "cat {../bare,lib}/a",
            ~s(echo "unclosed),
            "echo 'unclosed"
          ] do
        cmd = %{"command" => command}
        assert_raise ArgumentError, @ask_raise, fn -> decide("bash", cmd, root, env) end
        assert decide("bash", cmd, root, deny_env) == @bash_deny, command
      end

      # A deny rule wins over the guard's ask.
      deny_rule = [rules: [[tool: "bash", action: :deny]], repo_root: root]

      assert decide("bash", %{"command" => "cd .."}, root, deny_rule) ==
               {:deny, "the rule for bash denies the call"}
    end
  end

  test "request/2 builds approval blocks with guard notes and enforces byte/ask bounds" do
    req = &Approval.request/1

    assert req.(call("bash", nil, %{"command" => "mix test"})) == %{
             "kind" => "approval",
             "text" => "allow bash?",
             "tool" => "bash",
             "provider" => nil,
             "arguments" => ~s({"command":"mix test"})
           }

    assert %{"text" => "allow fileChange of codex?", "provider" => "codex"} =
             req.(call("fileChange", "codex", %{}))

    guard_req = Approval.request(call("bash", nil, %{"command" => "cd .."}), "edit guard: why")
    assert guard_req["text"] == "allow bash? edit guard: why"

    at = String.duplicate("a", Approval.max_name_bytes())
    refute Map.has_key?(req.(call(at, at, %{})), "cut")
    assert %{"tool" => ^at, "provider" => nil, "cut" => true} = req.(call(at <> "b", nil, %{}))
    assert %{"tool" => "t", "provider" => ^at, "cut" => true} = req.(call("t", at <> "b", %{}))

    # Multibyte UTF-8 characters split at the cut boundary are dropped.
    cut_tool = req.(call(String.duplicate("é", 129), nil, %{}))
    assert cut_tool["tool"] == String.duplicate("é", 128) and cut_tool["cut"] == true

    # `{"k":"…"}` adds 8 bytes around the value; `{"kk":"` (7 bytes) splits an é at 16,384.
    bytes = Approval.max_arguments_bytes()
    fits = %{"k" => String.duplicate("a", bytes - 8)}
    assert req.(call("t", nil, fits))["arguments"] == JSON.encode!(fits)
    refute Map.has_key?(req.(call("t", nil, fits)), "cut")

    over = req.(call("t", nil, %{"k" => String.duplicate("a", bytes - 7)}))
    assert over["cut"] == true and byte_size(over["arguments"]) == bytes

    split = req.(call("t", nil, %{"kk" => String.duplicate("é", 8_200)}))
    assert split["cut"] == true and byte_size(split["arguments"]) == bytes - 1
    assert String.valid?(split["arguments"])

    # Worst-case JSON expansion (control chars -> 6 bytes, quotes -> 2) stays under ask bounds.
    name = String.duplicate(<<1>>, 1_000)
    max_req = req.(call(name, name, %{"k" => String.duplicate(~s("), 20_000)}))
    assert max_req["cut"] == true and Helyx.UIBlock.envelope?(max_req)
    assert Helyx.Session.Input.json_object(max_req, Helyx.Session.Ask.max_request_bytes()) == :ok
    assert byte_size(JSON.encode!(max_req)) < 40_000

    # :not_running occurs when a call finishes while the gate asks (e.g. a taken steer).
    asked = &Approval.asked/1
    assert asked.({:ok, %{"decision" => "allow"}}) == {:allow, "the user allowed the call"}
    assert asked.({:ok, %{"decision" => "deny"}}) == {:deny, "the user denied the call"}
    assert asked.({:error, :not_running}) == {:deny, "the call no longer runs"}
    assert {:deny, "no user can approve the call in this run" <> _} = asked.({:error, :no_client})
  end

  describe "in a session" do
    setup %{tmp_dir: dir}, do: %{core: start_core(dir)}

    test "interactive ask: allow runs the tool, deny and malformed answers deny it",
         %{core: core, tmp_dir: dir} do
      {session, _ref} = handle = run(core, dir, answers: true)
      [ask] = of_type(collect_until(:ask), :ask)
      assert ask.tool == "read"

      assert ask.request == %{
               "kind" => "approval",
               "text" => "allow read?",
               "tool" => "read",
               "provider" => nil,
               "arguments" => ~s({"path":"a.txt"})
             }

      assert Session.answer(session, ask.ask_id, %{"decision" => "allow"}) == :ok
      {false, text} = handle |> finish_session() |> result()
      assert text =~ "the file"

      bad_msg = "the answer of the client was not an allow or a deny"

      for {answer, reason} <- [
            {%{"decision" => "deny"}, "the user denied the call"},
            {%{"decision" => "yes"}, bad_msg},
            {%{"decision" => "allow", "x" => 1}, bad_msg},
            {%{}, bad_msg}
          ] do
        {session, _ref} = handle = run(core, dir, answers: true)
        [ask] = of_type(collect_until(:ask), :ask)
        assert Session.answer(session, ask.ask_id, answer) == :ok
        assert handle |> finish_session() |> result() == {true, @deny_prefix <> reason}
      end
    end

    test "non-interactive runs: no client, rules, and broken config skip asking",
         %{core: core, tmp_dir: dir} do
      no_client = run_turn(core, dir, [])
      assert of_type(no_client, :ask) == []

      assert result(no_client) ==
               {true,
                @deny_prefix <>
                  "no user can approve the call in this run: no client that can answer is " <>
                  "attached, as in a print run or the session of a sub-agent; try another way"}

      put_env(rules: [[tool: "read", action: :deny]])
      deny_events = run_turn(core, dir)
      assert of_type(deny_events, :ask) == []
      assert result(deny_events) == {true, @deny_prefix <> "the rule for read denies the call"}

      put_env(rules: [[tool: "read", action: :allow]])
      allow_events = run_turn(core, dir)
      assert of_type(allow_events, :ask) == []
      assert {false, "the file" <> _} = result(allow_events)

      put_env(default: :maybe)
      broken_events = run_turn(core, dir)
      invalid = "its config :approval_hook is invalid: [:approval_hook, :default]; "
      assert result(broken_events) == {true, @fail_prefix <> invalid <> "the call was not run"}
      clear_env()
    end
  end

  test "limit/1 defaults, Core rejects bad limit_ms, and unanswered asks time out",
       %{tmp_dir: dir} do
    for {env, expected} <- [{[limit_ms: 1_500], 1_500}, {[limit_ms: nil], nil}] do
      put_env(env)
      assert Approval.limit(:before_tool) == expected
    end

    for env <- [nil, :bad, [], [rules: []]] do
      put_env(env)
      assert Approval.limit(:before_tool) == 600_000
    end

    for ms <- [600_001, 0, nil] do
      put_env(limit_ms: ms)
      name = :"approval_#{System.unique_integer([:positive])}"

      assert Helyx.Core.start_link(name: name, plugins: [Fake, Approval]) ==
               {:error, {:invalid_hook_limit, Approval}}
    end

    # Core reads hook limits at startup, so configure env before starting Core.
    put_env(limit_ms: 300)
    events = dir |> start_core() |> run_turn(dir)
    [ask] = of_type(events, :ask)
    assert [%{ask_id: id, outcome: :ended}] = of_type(events, :ask_end)
    assert id == ask.ask_id
    timeout_msg = "it ran past its limit of 300 ms; the call was not run"
    assert result(events) == {true, @fail_prefix <> timeout_msg}
  end
end
