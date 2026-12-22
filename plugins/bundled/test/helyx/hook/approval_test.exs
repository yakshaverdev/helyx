defmodule Helyx.Hook.ApprovalTest do
  # The approval gate (docs/features/approval-gate.md): its rules and
  # config with the config that the test passes, its request at the cut
  # bounds, and its ask in a session. Not async: the env key
  # `:approval_hook` of `helyx_plugins` is global.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.Hook.Approval
  alias Helyx.Message
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session

  @moduletag :tmp_dir

  setup do
    on_exit(fn -> Application.delete_env(:helyx_plugins, :approval_hook) end)
  end

  defp put_env(env), do: Application.put_env(:helyx_plugins, :approval_hook, env)

  defp call(tool, provider \\ nil, arguments \\ %{"path" => "a.txt"}),
    do: %{
      tool: tool,
      provider: provider,
      arguments: arguments,
      cwd: ".",
      session_id: "s",
      turn_id: "t",
      call_id: "c"
    }

  describe "the rules" do
    test "a rule of the tool decides, and the default decides with none" do
      env = [rules: [[tool: "read", action: :allow], [tool: "bash", action: :deny]]]

      assert Approval.decide(call("read"), env) == {:allow, "the rule for read allows the call"}
      assert Approval.decide(call("bash"), env) == {:deny, "the rule for bash denies the call"}

      assert Approval.decide(call("write"), env ++ [default: :deny]) ==
               {:deny, "no rule names write, and the default denies the call"}

      assert Approval.decide(call("write"), env ++ [default: :allow]) ==
               {:allow, "no rule names write, and the default allows the call"}
    end

    test "the provider of a rule names the provider's own tool; nil a Helyx tool" do
      env = [
        rules: [
          [tool: "fileChange", provider: "codex", action: :deny],
          [tool: "fileChange", provider: nil, action: :allow]
        ],
        default: :allow
      ]

      assert Approval.decide(call("fileChange", "codex"), env) ==
               {:deny, "the rule for fileChange of codex denies the call"}

      assert Approval.decide(call("fileChange"), env) ==
               {:allow, "the rule for fileChange allows the call"}

      assert Approval.decide(call("fileChange", "other"), env) ==
               {:allow, "no rule names fileChange of other, and the default allows the call"}
    end

    test "of the rules that match, a deny wins over an ask, and an ask over an allow" do
      rules = for action <- [:allow, :deny, :ask], do: [tool: "bash", action: action]
      assert {:deny, _} = Approval.decide(call("bash"), rules: rules)
      assert {:deny, _} = Approval.decide(call("bash"), rules: Enum.reverse(rules))

      # An ask over an allow: the ask runs, which raises outside a hook Task.
      rules = [[tool: "bash", action: :allow], [tool: "bash", action: :ask]]

      assert_raise ArgumentError, "context/0 runs only in a tool call", fn ->
        Approval.decide(call("bash"), rules: rules)
      end
    end

    test "no config, and no rule that matches, ask by default" do
      for env <- [nil, [], [rules: [[tool: "read", action: :allow]]]] do
        assert_raise ArgumentError, "context/0 runs only in a tool call", fn ->
          Approval.decide(call("bash"), env)
        end
      end
    end

    test "a broken config fails the hook, with the path of its first bad value" do
      for {env, path} <- [
            {:bad, [:approval_hook]},
            {[rules: [], rules: []], [:approval_hook]},
            {[mode: :ask], [:approval_hook]},
            {[rules: nil], [:approval_hook, :rules]},
            {[rules: [[tool: "a", action: :allow] | :tail]], [:approval_hook, :rules]},
            {[default: nil], [:approval_hook, :default]},
            {[default: :maybe], [:approval_hook, :default]},
            {[limit_ms: 0], [:approval_hook, :limit_ms]},
            {[rules: [:bad]], [:approval_hook, :rules, 0]},
            {[rules: [[tool: "a", action: :allow], [tool: "b"]]],
             [:approval_hook, :rules, 1, :action]},
            {[rules: [[action: :allow]]], [:approval_hook, :rules, 0, :tool]},
            {[rules: [[tool: nil, action: :allow]]], [:approval_hook, :rules, 0, :tool]},
            {[rules: [[tool: "a", provider: 1, action: :allow]]],
             [:approval_hook, :rules, 0, :provider]},
            {[rules: [[tool: "a", action: "allow"]]], [:approval_hook, :rules, 0, :action]},
            {[rules: [[tool: "a", action: :allow, action: :deny]]], [:approval_hook, :rules, 0]},
            {[rules: [[tool: "a", action: :allow, tools: ["b"]]]], [:approval_hook, :rules, 0]}
          ] do
        message = "its config :approval_hook is invalid: #{inspect(path)}"
        assert_raise ArgumentError, message, fn -> Approval.decide(call("read"), env) end
      end
    end

    test "limit/1 gives limit_ms as the config has it, else 600,000" do
      put_env(limit_ms: 1_500)
      assert Approval.limit(:before_tool) == 1_500

      for env <- [nil, :bad, [], [rules: []]] do
        put_env(env)
        assert Approval.limit(:before_tool) == 600_000
      end

      put_env(limit_ms: nil)
      assert Approval.limit(:before_tool) == nil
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

    @path_deny {:deny, "edit guard: path is outside the product repository"}
    @cwd_deny {:deny, "edit guard: the command runs outside the product repository"}
    @ask_raise "context/0 runs only in a tool call"

    defp at(call, cwd), do: %{call | cwd: cwd}

    test "an edit inside the repo is allowed", %{root: root, env: env} do
      for tool <- ["write", "edit"],
          path <- ["lib/a.ex", "./lib/../a.ex", Path.join(root, "b.ex")] do
        assert {:allow, _} = Approval.decide(at(call(tool, nil, %{"path" => path}), root), env)
      end

      assert {:allow, _} =
               Approval.decide(at(call("patch", nil, %{"file_path" => "c.ex"}), root), env)

      # Explicit rule for a provider-native tool inside the repo is allowed.
      provider_env = env ++ [rules: [[tool: "patch", provider: "x", action: :allow]]]

      assert {:allow, _} =
               Approval.decide(
                 at(call("patch", "x", %{"file_path" => "c.ex"}), root),
                 provider_env
               )
    end

    test "provider-native tools and unsandboxed bash under repo_root + default: :allow prompt unless explicitly allowed, while outside paths still enforce guards",
         ctx do
      outside = Path.join(ctx.outside, "secret.txt")

      for {tool, provider, args} <- [
            {"Bash", "claude-code", %{"command" => "rm -rf #{ctx.outside}"}},
            {"NotebookEdit", "claude-code", %{"notebook_path" => outside}},
            {"ExitPlanMode", "claude-code", %{}},
            {"commandExecution", "codex", %{"command" => "ls", "cwd" => "/"}},
            {"fileChange", "codex", %{"changes" => [%{"path" => outside}]}},
            {"bash", "opencode", %{"command" => "ls"}}
          ] do
        assert_raise ArgumentError, @ask_raise, fn ->
          Approval.decide(at(call(tool, provider, args), ctx.root), ctx.env)
        end
      end

      # Provider-native Write outside repo_root and explicit-allow provider bash outside repo_root still deny.
      assert Approval.decide(
               at(call("Write", "claude-code", %{"file_path" => outside}), ctx.root),
               ctx.env
             ) == @path_deny

      opencode_allow =
        ctx.env ++
          [
            bash_outside_repo: :deny,
            rules: [[tool: "bash", provider: "opencode", action: :allow]]
          ]

      assert {:deny, "edit guard: the command names a path outside" <> _} =
               Approval.decide(
                 at(call("bash", "opencode", %{"command" => "cat #{outside}"}), ctx.root),
                 opencode_allow
               )

      assert {:allow, _} =
               Approval.decide(
                 at(call("bash", "opencode", %{"command" => "ls lib"}), ctx.root),
                 opencode_allow
               )

      # Unsandboxed Helyx bash under default: :allow prompts unless explicitly allowed.
      prev_sandbox = Application.get_env(:helyx_plugins, :bash_sandbox)

      on_exit(fn ->
        if prev_sandbox == nil,
          do: Application.delete_env(:helyx_plugins, :bash_sandbox),
          else: Application.put_env(:helyx_plugins, :bash_sandbox, prev_sandbox)
      end)

      Application.put_env(:helyx_plugins, :bash_sandbox, :off)

      assert_raise ArgumentError, @ask_raise, fn ->
        Approval.decide(at(call("bash", nil, %{"command" => "mix test"}), ctx.root), ctx.env)
      end

      assert {:allow, _} =
               Approval.decide(
                 at(call("bash", nil, %{"command" => "mix test"}), ctx.root),
                 ctx.env ++ [rules: [[tool: "bash", action: :allow]]]
               )
    end

    test "a relative cwd resolves against the repo root", %{root: root, env: env} do
      assert {:allow, _} =
               Approval.decide(at(call("write", nil, %{"path" => "a.ex"}), "lib"), env)

      assert Approval.decide(at(call("write", nil, %{"path" => "../../x"}), "lib"), env) ==
               @path_deny

      assert {:allow, _} = Approval.decide(at(call("write"), root), env)
    end

    test "a ../ traversal out of the repo is denied", %{root: root, env: env} do
      for path <- ["../bare/x.ex", "lib/../../x.ex", "lib/../.."] do
        assert Approval.decide(at(call("edit", nil, %{"path" => path}), root), env) == @path_deny
      end
    end

    test "an absolute path outside the repo is denied", ctx do
      path = Path.join(ctx.outside, "approval.ex")

      for key <- ["path", "file_path"] do
        assert Approval.decide(at(call("write", nil, %{key => path}), ctx.root), ctx.env) ==
                 @path_deny
      end

      assert Approval.decide(
               at(call("fileChange", "codex", %{"path" => path}), ctx.root),
               ctx.env
             ) ==
               @path_deny
    end

    test "a tilde path outside the repo is denied", ctx do
      for tool <- ["write", "edit"],
          key <- ["path", "file_path"],
          path <- ["~", "~/outside.txt", "~root/outside.txt"] do
        assert Approval.decide(at(call(tool, nil, %{key => path}), ctx.root), ctx.env) ==
                 @path_deny
      end
    end

    test "a path through a symlink that leaves the repo is denied", ctx do
      File.ln_s!(ctx.outside, Path.join(ctx.root, "link"))
      File.ln_s!(Path.join(ctx.outside, "file.ex"), Path.join(ctx.root, "file.ex"))
      File.ln_s!("lib", Path.join(ctx.root, "inner"))

      for path <- ["link/x.ex", "file.ex", "link/../x.ex"] do
        assert Approval.decide(at(call("write", nil, %{"path" => path}), ctx.root), ctx.env) ==
                 @path_deny
      end

      assert {:allow, _} =
               Approval.decide(
                 at(call("write", nil, %{"path" => "inner/x.ex"}), ctx.root),
                 ctx.env
               )
    end

    test "a path through a symlink that escapes lexically via Path.expand is denied", ctx do
      deep = Path.join(ctx.root, "a/b")
      File.mkdir_p!(deep)
      File.ln_s!(deep, Path.join(ctx.root, "link"))

      home = Path.expand("~")

      tilde_escape =
        if String.starts_with?(ctx.root, home <> "/") do
          ["~/" <> Path.relative_to(ctx.root, home) <> "/link/../../outside.txt"]
        else
          []
        end

      escapes =
        [
          "link/../../outside.txt",
          "link/../../../outside.txt",
          Path.join(ctx.root, "link/../../outside.txt"),
          "~/repo/link/../../outside.txt"
        ] ++ tilde_escape

      for path <- escapes do
        for tool <- ["write", "edit"] do
          assert Approval.decide(at(call(tool, nil, %{"path" => path}), ctx.root), ctx.env) ==
                   @path_deny,
                 "#{tool} #{path}"
        end

        assert Approval.decide(
                 at(call("bash", nil, %{"command" => "ls", "workdir" => path}), ctx.root),
                 ctx.env
               ) == @cwd_deny,
               "bash workdir #{path}"
      end

      assert Approval.decide(
               at(call("bash", nil, %{"command" => "cat link/../../outside.txt"}), ctx.root),
               ctx.env ++ [bash_outside_repo: :deny]
             ) == {:deny, "edit guard: the command names a path outside the product repository"}

      # Both realpath (repo/a/inside.txt) and Path.expand (repo/inside.txt) stay inside.
      assert {:allow, _} =
               Approval.decide(
                 at(call("write", nil, %{"path" => "link/../inside.txt"}), ctx.root),
                 ctx.env
               )
    end

    test "a symlink loop does not hang the guard", ctx do
      File.ln_s!("b", Path.join(ctx.root, "a"))
      File.ln_s!("a", Path.join(ctx.root, "b"))
      assert {_, _} = Approval.decide(at(call("write", nil, %{"path" => "a"}), ctx.root), ctx.env)
    end

    test "the read-only Helyx tools are exempt", ctx do
      path = Path.join(ctx.outside, "approval.ex")

      for tool <- ["read", "find", "grep"] do
        assert {:allow, _} =
                 Approval.decide(at(call(tool, nil, %{"path" => path}), ctx.root), ctx.env)
      end
    end

    test "bash with a cwd or workdir outside the repo is denied", ctx do
      bash = call("bash", nil, %{"command" => "ls"})
      assert Approval.decide(at(bash, ctx.outside), ctx.env) == @cwd_deny

      for tool <- ["bash", "shell"],
          workdir <- ["../bare", "~", "~/sub", "~root/sub"] do
        bash = call(tool, nil, %{"command" => "ls", "workdir" => workdir})
        assert Approval.decide(at(bash, ctx.root), ctx.env) == @cwd_deny
      end

      for env <- [ctx.env, [rules: [[tool: "bash", action: :allow]], repo_root: ctx.root]] do
        assert Approval.decide(at(call("bash", nil, %{"command" => "ls"}), ctx.outside), env) ==
                 @cwd_deny
      end
    end

    test "bash in the repo on repo paths is allowed", ctx do
      # Explicit allow rule keeps this path-parser test independent of host bwrap availability.
      bash_env = ctx.env ++ [rules: [[tool: "bash", action: :allow]]]

      for command <- [
            "ls lib",
            "mix test > out.txt 2>/dev/null",
            "cat lib/a.ex | wc -l",
            "curl -o/dev/null https://example.com",
            "curl -o#{ctx.root}/out.txt https://example.com",
            "curl -o./out.txt https://example.com",
            "gcc -Iinclude/foo main.c",
            "curl -oout/file.txt https://example.com",
            "make -Cbuild/sub",
            "sed -es/foo/bar/ lib/a.ex",
            ~s(git commit -m"feat/foo"),
            "awk '{print $1}' lib/a.ex",
            "sed -n 's/$//p' lib/a.ex",
            "cat lib/{a,b}.ex"
          ] do
        assert {:allow, _} =
                 Approval.decide(
                   at(call("bash", nil, %{"command" => command}), ctx.root),
                   bash_env
                 ),
               command
      end
    end

    test "bash that names a path outside the repo asks, or denies by config", ctx do
      commands = [
        "cd ..",
        "cd lib && cd ../..",
        "rm -rf #{ctx.outside}",
        "echo x > #{ctx.outside}/a",
        "cp a.ex --target=#{ctx.outside}",
        "mv a ~/b",
        "cat ~root/.bashrc",
        "echo $HOME",
        ~s(echo "$HOME/x"),
        ~s(echo "'$HOME'"),
        ~s(echo \\'$HOME),
        ~s(echo 'a\\'$HOME),
        "cat $HOME/.ssh/id_rsa",
        "cat ${HOME}/x",
        "echo $(cat /etc/passwd)",
        "curl -o/etc/passwd https://example.com",
        "curl -o./../outside.txt https://example.com",
        "tar -f/tmp/x",
        "git -C#{ctx.outside} status",
        "gcc -I~/x main.c",
        "make -C../bare",
        "foo -9/etc/passwd",
        "foo -o:/etc/passwd",
        "cat\t/etc/passwd",
        "ls\ncat /etc/passwd",
        "ls\r\ncat /etc/passwd",
        "ls\n/etc/passwd",
        "cat</etc/passwd",
        "echo x>/etc/foo",
        "echo x>>../bare/a",
        "cat {/etc/passwd,}",
        "cat {../bare,lib}/a",
        ~s(echo "unclosed),
        "echo 'unclosed"
      ]

      for command <- commands do
        bash = at(call("bash", nil, %{"command" => command}), ctx.root)

        assert_raise ArgumentError, @ask_raise, fn -> Approval.decide(bash, ctx.env) end

        assert Approval.decide(bash, ctx.env ++ [bash_outside_repo: :deny]) ==
                 {:deny, "edit guard: the command names a path outside the product repository"},
               command
      end
    end

    test "a deny rule wins over the ask of the guard", ctx do
      bash = at(call("bash", nil, %{"command" => "cd .."}), ctx.root)
      env = [rules: [[tool: "bash", action: :deny]], repo_root: ctx.root]
      assert Approval.decide(bash, env) == {:deny, "the rule for bash denies the call"}
    end

    test "the ask of the guard says why" do
      block = Approval.request(call("bash", nil, %{"command" => "cd .."}), "edit guard: why")
      assert block["text"] == "allow bash? edit guard: why"
    end

    test "with no repo_root nothing is guarded", ctx do
      path = Path.join(ctx.outside, "x")
      assert {:allow, _} = Approval.decide(call("write", nil, %{"path" => path}), default: :allow)
    end

    test "a bad repo_root or bash_outside_repo fails the hook" do
      for {env, key} <- [
            {[repo_root: "relative"], :repo_root},
            {[repo_root: nil], :repo_root},
            {[repo_root: "/r", bash_outside_repo: :allow], :bash_outside_repo}
          ] do
        message = "its config :approval_hook is invalid: #{inspect([:approval_hook, key])}"
        assert_raise ArgumentError, message, fn -> Approval.decide(call("read"), env) end
      end
    end
  end

  describe "the request" do
    test "an approval block of the call" do
      assert Approval.request(call("bash", nil, %{"command" => "mix test"})) == %{
               "kind" => "approval",
               "text" => "allow bash?",
               "tool" => "bash",
               "provider" => nil,
               "arguments" => ~s({"command":"mix test"})
             }

      assert %{"text" => "allow fileChange of codex?", "provider" => "codex"} =
               Approval.request(call("fileChange", "codex", %{}))
    end

    test "tool and provider are cut at 256 bytes, the arguments at 16,384" do
      max = Approval.max_name_bytes()
      at = String.duplicate("a", max)
      refute Map.has_key?(Approval.request(call(at, at, %{})), "cut")

      assert %{"tool" => ^at, "provider" => nil, "cut" => true} =
               Approval.request(call(at <> "b", nil, %{}))

      assert %{"tool" => "t", "provider" => ^at, "cut" => true} =
               Approval.request(call("t", at <> "b", %{}))

      # A multibyte character that the cut splits is dropped.
      request = Approval.request(call(String.duplicate("é", 129), nil, %{}))
      assert request["tool"] == String.duplicate("é", 128)
      assert request["cut"] == true

      # The JSON text `{"k":"…"}` has 8 bytes beside the value.
      bytes = Approval.max_arguments_bytes()
      fits = %{"k" => String.duplicate("a", bytes - 8)}
      assert Approval.request(call("t", nil, fits))["arguments"] == JSON.encode!(fits)
      refute Map.has_key?(Approval.request(call("t", nil, fits)), "cut")

      over = %{"k" => String.duplicate("a", bytes - 7)}
      request = Approval.request(call("t", nil, over))
      assert request["cut"] == true
      assert byte_size(request["arguments"]) == bytes
    end

    test "a cut of the arguments that splits a character drops it" do
      # `{"kk":"` is 7 bytes, so the cut at 16,384 splits an é.
      request = Approval.request(call("t", nil, %{"kk" => String.duplicate("é", 8_200)}))
      assert request["cut"] == true
      assert byte_size(request["arguments"]) == Approval.max_arguments_bytes() - 1
      assert String.valid?(request["arguments"])
    end

    test "the largest request is a UI block under the bound of an ask" do
      # Each byte a control character, six bytes of JSON; each byte of the
      # arguments text a quote, two.
      name = String.duplicate(<<1>>, 1_000)
      request = Approval.request(call(name, name, %{"k" => String.duplicate(~s("), 20_000)}))
      assert request["cut"] == true
      assert Helyx.UIBlock.envelope?(request)

      assert Helyx.Session.Input.json_object(request, Helyx.Session.Ask.max_request_bytes()) ==
               :ok

      assert byte_size(JSON.encode!(request)) < 40_000
    end
  end

  describe "in a session" do
    setup %{tmp_dir: dir} do
      core = :"approval_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Helyx.Core, name: core, plugins: [Fake, Helyx.Tool.Read, Helyx.Hook.Approval]}
      )

      File.write!(Path.join(dir, "a.txt"), "the file\n")
      %{core: core}
    end

    defp run(core, dir, subscribe_opts) do
      model = "approval_#{System.unique_integer([:positive])}"
      call = %ToolCall{id: "r1", name: "read", arguments: %{"path" => "a.txt"}}
      :ok = Fake.script(core, model, [[call], ["Done."]])
      {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
      {:ok, _snapshot, _ref} = Session.subscribe(session, subscribe_opts)
      :ok = Session.prompt(session, "go")
      session
    end

    defp result(events) do
      [%{message: message}] = of_type(events, :tool_execution_end)
      {message.is_error, Message.text(message)}
    end

    test "the user allows the call, and it runs", %{core: core, tmp_dir: dir} do
      session = run(core, dir, answers: true)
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
      {false, text} = result(collect_until(:turn_end))
      assert text =~ "the file"
    end

    test "the user denies the call, and any other answer denies it", %{core: core, tmp_dir: dir} do
      for {answer, reason} <- [
            {%{"decision" => "deny"}, "the user denied the call"},
            {%{"decision" => "yes"}, "the answer of the client was not an allow or a deny"},
            {%{"decision" => "allow", "x" => 1},
             "the answer of the client was not an allow or a deny"},
            {%{}, "the answer of the client was not an allow or a deny"}
          ] do
        session = run(core, dir, answers: true)
        [ask] = of_type(collect_until(:ask), :ask)
        assert Session.answer(session, ask.ask_id, answer) == :ok

        assert result(collect_until(:turn_end)) ==
                 {true, "the hook Helyx.Hook.Approval denied the call: #{reason}"}
      end
    end

    test "with no client that can answer, the call is denied at once", %{core: core, tmp_dir: dir} do
      run(core, dir, [])
      events = collect_until(:turn_end)
      assert of_type(events, :ask) == []

      assert result(events) ==
               {true,
                "the hook Helyx.Hook.Approval denied the call: no user can approve the call " <>
                  "in this run: no client that can answer is attached, as in a print run or " <>
                  "the session of a sub-agent; try another way"}
    end

    test "a rule allows or denies with no ask", %{core: core, tmp_dir: dir} do
      put_env(rules: [[tool: "read", action: :deny]])
      run(core, dir, answers: true)
      events = collect_until(:turn_end)
      assert of_type(events, :ask) == []

      assert result(events) ==
               {true,
                "the hook Helyx.Hook.Approval denied the call: the rule for read denies the call"}

      put_env(rules: [[tool: "read", action: :allow]])
      run(core, dir, answers: true)
      assert {false, "the file" <> _} = result(collect_until(:turn_end))
    end

    test "a broken config denies the call", %{core: core, tmp_dir: dir} do
      put_env(default: :maybe)
      run(core, dir, answers: true)

      assert result(collect_until(:turn_end)) ==
               {true,
                "the hook Helyx.Hook.Approval failed: its config :approval_hook is invalid: " <>
                  "[:approval_hook, :default]; the call was not run"}
    end
  end

  describe "the reply of the ask" do
    # The session gives `:not_running` when the result of the call joins
    # the transcript while the gate asks, as at a taken steer
    # (docs/features/ui-blocks.md); the provider that does it is a test
    # plugin of Core, so the answer to each reply is tested here.
    test "each reply of Helyx.Hook.ask/1 gives its answer" do
      assert Approval.asked({:ok, %{"decision" => "allow"}}) ==
               {:allow, "the user allowed the call"}

      assert Approval.asked({:ok, %{"decision" => "deny"}}) == {:deny, "the user denied the call"}
      assert Approval.asked({:error, :not_running}) == {:deny, "the call no longer runs"}

      assert {:deny, "no user can approve the call in this run" <> _} =
               Approval.asked({:error, :no_client})
    end
  end

  describe "the limit" do
    test "Core refuses a bad limit_ms at its start" do
      for ms <- [600_001, 0, nil] do
        put_env(limit_ms: ms)
        name = :"approval_#{System.unique_integer([:positive])}"

        assert Helyx.Core.start_link(name: name, plugins: [Fake, Helyx.Hook.Approval]) ==
                 {:error, {:invalid_hook_limit, Helyx.Hook.Approval}}
      end
    end

    # The limit is read at Core start, so the env is set before it.
    test "past its limit with no answer, the call is denied and the ask ends", %{tmp_dir: dir} do
      put_env(limit_ms: 300)
      core = :"approval_#{System.unique_integer([:positive])}"

      start_supervised!(
        {Helyx.Core, name: core, plugins: [Fake, Helyx.Tool.Read, Helyx.Hook.Approval]}
      )

      File.write!(Path.join(dir, "a.txt"), "the file\n")
      run(core, dir, answers: true)
      events = collect_until(:turn_end)
      [ask] = of_type(events, :ask)
      assert [%{ask_id: id, outcome: :ended}] = of_type(events, :ask_end)
      assert id == ask.ask_id

      assert result(events) ==
               {true,
                "the hook Helyx.Hook.Approval failed: it ran past its limit of 300 ms; " <>
                  "the call was not run"}
    end
  end
end
