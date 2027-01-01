defmodule Helyx.Hook.ApprovalTest do
  # The approval gate: rules, request bounds,
  # and session ask lifecycle. Not async: `:approval_hook` is global.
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
  @deny_prefix "the hook Helyx.Hook.Approval denied the call: "
  @fail_prefix "the hook Helyx.Hook.Approval failed: "

  setup do
    on_exit(fn -> Application.delete_env(:helyx_plugins, :approval_hook) end)
  end

  defp put_env(env), do: Application.put_env(:helyx_plugins, :approval_hook, env)
  defp clear_env, do: Application.delete_env(:helyx_plugins, :approval_hook)

  defp call(tool, provider \\ nil, arguments \\ %{"path" => "a.txt"}, cwd \\ "."),
    do: Map.merge(@base_call, %{tool: tool, provider: provider, arguments: arguments, cwd: cwd})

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
            {[repo_root: "/r"], []},
            {[bash_outside_repo: :deny], []},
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

  test "request/1 builds approval blocks and enforces byte/ask bounds" do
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

      # allow_session grants subsequent calls of that tool in the same session, not other sessions.
      model = "approval_#{System.unique_integer([:positive])}"
      c1 = %ToolCall{id: "s1", name: "read", arguments: %{"path" => "a.txt"}}
      c2 = %ToolCall{id: "s2", name: "read", arguments: %{"path" => "a.txt"}}
      :ok = Fake.script(core, model, [[c1], [c2], ["Done."]])
      {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
      {:ok, _snap, ref} = Session.subscribe(session, answers: true)
      :ok = Session.prompt(session, "go")
      [ask] = of_type(collect_until(:ask), :ask)
      assert Session.answer(session, ask.ask_id, %{"decision" => "allow_session"}) == :ok
      events = finish_session({session, ref})
      assert of_type(events, :ask) == []
      assert length(of_type(events, :tool_execution_end)) == 2
      assert Enum.all?(of_type(events, :tool_execution_end), &(not &1.message.is_error))

      bad_msg = "the answer of the client was not an allow or a deny"

      # Malformed allow_session must deny AND must not grant the subsequent call.
      model_bad = "bad_grant_#{System.unique_integer([:positive])}"
      :ok = Fake.script(core, model_bad, [[c1], [c2], ["Done."]])
      {:ok, s_bad} = Session.start(core, model: "fake/#{model_bad}", cwd: dir)
      {:ok, _snap, ref_bad} = Session.subscribe(s_bad, answers: true)
      :ok = Session.prompt(s_bad, "go")
      [ask_bad1] = of_type(collect_until(:ask), :ask)

      assert Session.answer(s_bad, ask_bad1.ask_id, %{"decision" => "allow_session", "extra" => 1}) ==
               :ok

      ev_mid = collect_until(:ask)
      [ask_bad2] = of_type(ev_mid, :ask)
      assert Session.answer(s_bad, ask_bad2.ask_id, %{"decision" => "deny"}) == :ok
      bad_events = ev_mid ++ finish_session({s_bad, ref_bad})
      assert [r1, r2] = of_type(bad_events, :tool_execution_end)
      assert r1.message.is_error and Message.text(r1.message) == @deny_prefix <> bad_msg
      assert r2.message.is_error and Message.text(r2.message) =~ "the user denied the call"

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
