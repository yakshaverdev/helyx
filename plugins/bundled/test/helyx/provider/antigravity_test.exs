defmodule Helyx.Provider.AntigravityTest do
  # A fake ACP agent: it logs each line it reads to `stdin.log`; for a
  # request or notification of method M it prints `on.M` (M with `/` as
  # `_`), and for a response with id N it prints `reply.N`. In the printed
  # lines `"@"` is the id of the line read and `"@P"` the id of the last
  # `session/prompt`.
  use ExUnit.Case, async: true

  import Helyx.Test.HarnessDriver

  alias Helyx.{HarnessIO, Message}
  alias Helyx.Provider.Antigravity

  @moduletag :tmp_dir

  @fake ~S"""
  #!/usr/bin/env perl
  use strict; use warnings; use JSON::PP; use File::Basename;
  $| = 1;
  my $d = dirname($0);
  my $prompt = "";
  open(my $alog, '>>', "$d/argv.log") or die;
  $alog->autoflush(1);
  print $alog join(" ", @ARGV), "\n";
  open(my $log, '>>', "$d/stdin.log") or die;
  $log->autoflush(1);
  if (-f "$d/delay_ms") {
    open(my $df, '<', "$d/delay_ms");
    my $ms = <$df> // 0;
    select(undef, undef, undef, $ms / 1000) if $ms > 0;
  }
  if (-f "$d/flood") {
    while (1) { print "{\"method\":\"session/update\",\"params\":{}}\n"; select(undef, undef, undef, 0.005); }
  }
  while (my $line = <STDIN>) {
    print $log $line;
    my $o = eval { decode_json($line) } or next;
    my $id = $o->{id} // "";
    my $val = (ref($o->{params}) eq "HASH" && defined $o->{params}{value}) ? $o->{params}{value} : "";
    my $name = defined $o->{method} ? "on." . ($o->{method} =~ tr{/}{_}r) : "reply.$id";
    $prompt = $id if ($o->{method} // "") eq "session/prompt";
    open(my $in, '<', "$d/$name") or next;
    while (my $out = <$in>) {
      $out =~ s/"\@P"/$prompt/g;
      $out =~ s/"\@"/$id/g;
      $out =~ s/\@V/$val/g;
      print $out;
    }
  }
  """

  @call %{toolCallId: "c1", title: "Run ls", kind: "execute"}
  @tool Map.merge(@call, %{sessionUpdate: "tool_call", rawInput: %{command: "ls"}})

  @asking %{
    id: 7,
    method: "session/request_permission",
    params: %{
      sessionId: "s1",
      toolCall: @call,
      options: [%{optionId: "yes", kind: "allow_once"}, %{optionId: "no", kind: "reject_once"}]
    }
  }

  setup do
    Helyx.Test.Hands.fake()
    :ok
  end

  defp fake(tmp, name, scripts \\ [], opts \\ []) do
    dir = Path.join(tmp, name)
    File.mkdir_p!(dir)
    bin_name = Keyword.get(opts, :exe, "agy")
    exe = Path.join(dir, bin_name)
    File.write!(exe, @fake)
    File.chmod!(exe, 0o755)
    modes = %{availableModes: [%{id: "default"}, %{id: "plan"}]}

    config_options = [
      %{
        id: "model",
        category: "model",
        type: "select",
        currentValue: "gemini-4-hydrogen",
        options: [
          %{value: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen"},
          %{value: "gemini-4-neon", name: "Gemini 4 Neon"},
          %{value: "m", name: "Test M"}
        ]
      }
    ]

    init = %{protocolVersion: 1, agentCapabilities: %{loadSession: true}}
    on(dir, "initialize", [%{id: "@", result: init}])

    on(dir, "session/new", [
      %{id: "@", result: %{sessionId: "s1", modes: modes, configOptions: config_options}}
    ])

    on(dir, "session/set_config_option", [
      %{
        id: "@",
        result: %{configOptions: [%{id: "model", category: "model", currentValue: "@V"}]}
      }
    ])

    on(dir, "session/set_mode", [%{id: "@", result: %{}}])
    for {key, lines} <- scripts, do: on(dir, key, lines)
    dir
  end

  defp on(dir, "reply." <> _ = f, lines), do: put(dir, f, lines)
  defp on(dir, name, lines), do: put(dir, "on." <> String.replace(name, "/", "_"), lines)
  defp put(d, f, ls), do: File.write!(Path.join(d, f), Enum.map(ls, &[JSON.encode!(&1), "\n"]))
  defp update(u), do: %{method: "session/update", params: %{sessionId: "s1", update: u}}
  defp chunk(kind, text), do: update(%{sessionUpdate: kind, content: %{type: "text", text: text}})
  defp ended(reason), do: %{id: "@P", result: %{stopReason: reason}}
  defp tool(status, fields \\ %{}), do: Map.merge(@tool, Map.put(fields, :status, status))
  defp ended?(a), do: Enum.any?(a, &match?({:event, _, {k, _}} when k in [:done, :error], &1))
  defp approval?(a), do: Enum.any?(a, &match?({:event, _, {:approval, _, _}}, &1))
  defp events(actions), do: for({:event, "t1", event} <- actions, do: event)
  defp sent_msg(dir, method), do: Enum.find(lines(dir), &(&1["method"] == method))
  defp sent(dir, method), do: sent_msg(dir, method)["params"]

  defp lines(dir) do
    dir
    |> Path.join("stdin.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  defp outcome(dir, id) do
    dir
    |> lines()
    |> Enum.find(&(&1["id"] == id and not Map.has_key?(&1, "method")))
    |> get_in(["result", "outcome"])
  end

  defp connect(dir, opts) do
    model = Keyword.get(opts, :model, "m")
    program = Keyword.get(opts, :program, Path.join(dir, "agy"))

    Antigravity.init(
      model,
      [],
      [cwd: dir, program: program] ++ Keyword.drop(opts, [:model, :program])
    )
  end

  defp ask(state, request) do
    from = make_ref()
    {:ok, actions, state} = Antigravity.request(request, from, state)
    {from, actions, state}
  end

  defp start_turn(dir, opts) do
    {:ok, state} = connect(dir, opts)
    ask(state, {:turn, "t1", %Helyx.Context{messages: [Message.user("go")]}})
  end

  defp run_turn(dir, opts \\ []) do
    {from, actions, state} = start_turn(dir, opts)
    assert [{:reply, ^from, :ok} | _] = actions
    {actions, state} = pump(Antigravity, state, actions, &ended?/1)
    close(state)
    events(actions)
  end

  defp open_approval(tmp, name, scripts \\ []) do
    dir = fake(tmp, name, [{"session/prompt", [update(tool("pending")), @asking]} | scripts])
    {_from, actions, state} = start_turn(dir, permission_mode: :supervised)
    {actions, state} = pump(Antigravity, state, actions, &approval?/1)
    {dir, events(actions), state}
  end

  defp close(state) do
    {from, [], state} = ask(state, :close)
    assert {[{:reply, ^from, :ok}], _state} = pump(Antigravity, state, [], replied?(from))
  end

  test "turn streams thinking, text, and tool calls, checks wire, and status", %{tmp_dir: tmp} do
    content = [%{type: "content", content: %{type: "text", text: "a.txt"}}]

    done = %{
      sessionUpdate: "tool_call_update",
      toolCallId: "c1",
      status: "completed",
      content: content
    }

    prompt = [
      chunk("agent_thought_chunk", "hmm"),
      chunk("agent_message_chunk", "Listing."),
      update(tool("pending")),
      update(done),
      chunk("agent_message_chunk", "Done."),
      ended("end_turn")
    ]

    dir =
      fake(tmp, "stream", [
        {"session/new",
         [
           %{id: "@", result: %{sessionId: "s1", modes: %{availableModes: [%{id: "default"}]}}},
           update(%{
             sessionUpdate: "available_commands_update",
             availableCommands: [
               %{name: "plan", description: "Create a plan", input: %{hint: "<topic>"}}
             ]
           })
         ]},
        {"session/prompt", prompt}
      ])

    core = :"agy_cmd_#{System.unique_integer([:positive])}"
    Helyx.MCPServer.ensure_table(core)
    start_supervised!({Helyx.MCPServer, {core, "http://127.0.0.1:0/mcp"}})
    stored = HarnessIO.session_id("s1", ["acp"])
    args = %{"command" => "ls", "title" => "Run ls"}
    call = %Message.ToolCall{id: "c1", name: "execute", arguments: args}

    assert [
             {:resume_id, ^stored, 0},
             {:thinking_delta, "hmm"},
             {:text_delta, "Listing."},
             {:tool_call, ^call},
             {:tool_result, "c1", {:ok, "a.txt"}},
             {:text_delta, "Done."},
             {:done, %{stop_reason: :end_turn, usage: nil}}
           ] = run_turn(dir, core: core)

    assert [
             %{
               "name" => "plan",
               "description" => "Create a plan",
               "hint" => "<topic>",
               "source" => "harness"
             }
           ] = Helyx.MCPServer.commands(core, "antigravity", dir)

    assert %{"protocolVersion" => 1} = sent(dir, "initialize")
    assert %{"cwd" => ^dir, "mcpServers" => []} = sent(dir, "session/new")

    assert %{"sessionId" => "s1", "prompt" => [%{"type" => "text", "text" => "go"}]} =
             sent(dir, "session/prompt")

    assert sent_msg(dir, "session/set_mode") == nil

    # Request order: initialize -> session/new -> session/set_config_option(model) -> session/prompt
    methods = Enum.map(lines(dir), & &1["method"])
    assert methods == ["initialize", "session/new", "session/set_config_option", "session/prompt"]

    assert %{"sessionId" => "s1", "configId" => "model", "value" => "m"} =
             sent(dir, "session/set_config_option")

    assert File.read!(Path.join(dir, "argv.log")) == "acp\n"
  end

  test "discovers models via agy acp without prompting and distinguishes missing, unauthenticated, empty, and bounded results",
       %{tmp_dir: tmp} do
    # 1. Missing executable -> :not_found, available: false
    missing = Path.join(tmp, "does-not-exist-agy")
    assert {:error, :not_found} = Antigravity.discover(program: missing)

    assert %{kind: :harness, available: false, models: [], model_info: [], reason: :not_found} =
             Antigravity.status(program: missing)

    # 2. Unauthenticated ACP error (-32000) -> :unauthenticated, available: false
    unauth =
      fake(tmp, "unauth", [
        {"session/new", [%{id: "@", error: %{code: -32_000, message: "Authentication required"}}]}
      ])

    assert {:error, :unauthenticated} = Antigravity.discover(program: Path.join(unauth, "agy"))

    assert %{
             kind: :harness,
             available: false,
             models: [],
             model_info: [],
             reason: :unauthenticated
           } = Antigravity.status(program: Path.join(unauth, "agy"))

    # 3. Authenticated with no models -> available: true, models: [], reason: :no_models
    empty = fake(tmp, "empty", [{"session/new", [%{id: "@", result: %{sessionId: "s1"}}]}])

    assert %{kind: :harness, available: true, models: [], model_info: [], reason: :no_models} =
             Antigravity.status(program: Path.join(empty, "agy"))

    # 4. Grouped + flat configOptions + thought_level effort + explicit program override + no prompt sent
    grouped_opts = [
      %{
        id: "model",
        category: "model",
        type: "select",
        currentValue: "gemini-4-neon",
        options: [
          %{value: "gemini-4-neon", name: "Gemini 4 Neon"},
          %{value: "bad id with space", name: "Ignored"},
          %{value: "bad\u00A0nbsp", name: "Ignored NBSP"},
          %{
            group: "other",
            name: "Other",
            options: [%{value: "gemini-4-carbon", name: "Gemini 4 Carbon"}]
          }
        ]
      },
      %{
        id: "thought_level",
        category: "thought_level",
        type: "select",
        currentValue: "High",
        options:
          [
            %{value: "Low", name: "Low"},
            %{value: "High", name: "High"},
            %{value: "Max", name: "Max"}
          ] ++ for(i <- 1..20, do: %{value: "level-#{i}", name: "Level #{i}"})
      }
    ]

    grouped =
      fake(
        tmp,
        "grouped",
        [{"session/new", [%{id: "@", result: %{sessionId: "s1", configOptions: grouped_opts}}]}],
        exe: "custom-agy"
      )

    custom_exe = Path.join(grouped, "custom-agy")
    status = Antigravity.status(program: custom_exe)

    assert %{
             kind: :harness,
             available: true,
             models: ["gemini-4-carbon", "gemini-4-neon"],
             model_info: [
               %{
                 id: "gemini-4-carbon",
                 display_name: "Gemini 4 Carbon",
                 billing: :unknown,
                 effort_levels: [],
                 default_effort: nil
               },
               %{
                 id: "gemini-4-neon",
                 display_name: "Gemini 4 Neon",
                 billing: :unknown,
                 effort_levels: efforts,
                 default_effort: "high"
               }
             ]
           } = status

    assert length(efforts) == 16
    assert Enum.take(efforts, 3) == ["low", "high", "max"]

    # Discovery must never send session/prompt.
    refute Enum.any?(lines(grouped), &(&1["method"] == "session/prompt"))

    # 5. Legacy models.availableModels discovery + bounded cap at 100 models
    many =
      for i <- 1..120,
          do: %{modelId: "model-#{String.pad_leading("#{i}", 3, "0")}", name: "Model #{i}"}

    legacy =
      fake(tmp, "legacy", [
        {"session/new",
         [%{id: "@", result: %{sessionId: "s1", models: %{availableModels: many}}}]}
      ])

    legacy_status = Antigravity.status(program: Path.join(legacy, "agy"))
    assert length(legacy_status.models) == 100
    assert hd(legacy_status.models) == "model-001"

    # 6. Hung probe and continuous output flood both hit the deadline cleanly
    hung = fake(tmp, "hung", [{"session/new", []}])

    assert {:error, :timeout} =
             Antigravity.discover(program: Path.join(hung, "agy"), timeout_ms: 150)

    flood = fake(tmp, "flood")
    File.write!(Path.join(flood, "flood"), "1")

    assert {:error, :timeout} =
             Antigravity.discover(program: Path.join(flood, "agy"), timeout_ms: 100)
  end

  test "caches discovery, deduplicates concurrent probes, isolates custom env, and keeps last-good on transient failure",
       %{tmp_dir: tmp} do
    on_exit(fn -> Antigravity.clear_cache() end)
    Antigravity.clear_cache()

    dir = fake(tmp, "cached")
    exe = Path.join(dir, "agy")
    File.write!(Path.join(dir, "delay_ms"), "80")

    # 1. Single-flight: 4 concurrent cached probes spawn only 1 subprocess.
    results =
      1..4
      |> Task.async_stream(fn _ -> Antigravity.status(program: exe, cache: true) end,
        max_concurrency: 4
      )
      |> Enum.map(fn {:ok, status} -> status end)

    assert Enum.all?(results, &(&1.available and "gemini-4-neon" in &1.models))
    assert length(String.split(File.read!(Path.join(dir, "argv.log")), "\n", trim: true)) == 1

    # 2. Cache hit serves immediately without spawning another subprocess.
    assert %{available: true, models: [_ | _]} = Antigravity.status(program: exe, cache: true)
    assert length(String.split(File.read!(Path.join(dir, "argv.log")), "\n", trim: true)) == 1

    # 3. Custom :env ALWAYS bypasses cache (even with cache: true) and does not pollute default cache.
    assert %{available: true} =
             Antigravity.status(program: exe, cache: true, env: %{"ANTIGRAVITY_PROFILE" => "alt"})

    assert length(String.split(File.read!(Path.join(dir, "argv.log")), "\n", trim: true)) == 2

    # 3b. A slow failing probe preserves a newer cache entry written while it was in flight.
    Antigravity.clear_cache()
    File.rm!(Path.join(dir, "delay_ms"))
    on(dir, "session/new", [])

    slow_probe =
      Task.async(fn ->
        Antigravity.status(program: exe, cache: true, timeout_ms: 150, err_ttl_ms: 60_000)
      end)

    Process.sleep(40)
    updated_at = System.monotonic_time(:microsecond)
    expires_at = System.monotonic_time(:millisecond) + 60_000

    fresh =
      {:ok,
       %{
         models: [{"gemini-4-neon", %Helyx.ModelInfo{name: "Neon"}}],
         current_model: "gemini-4-neon",
         effort: nil
       }}

    Application.put_env(
      :helyx_plugins,
      :antigravity_models_cache,
      {exe, fresh, fresh, updated_at, expires_at}
    )

    assert %{available: true, models: ["gemini-4-neon"]} = Task.await(slow_probe, 2_000)

    assert %{available: true, models: ["gemini-4-neon"]} =
             Antigravity.status(program: exe, cache: true)

    # 4. Transient timeout after TTL expiry retains last-good model list.
    Antigravity.clear_cache()

    on(dir, "session/new", [
      %{
        id: "@",
        result: %{
          sessionId: "s1",
          configOptions: [
            %{
              id: "model",
              category: "model",
              currentValue: "gemini-4-neon",
              options: [%{value: "gemini-4-neon", name: "Neon"}]
            }
          ]
        }
      }
    ])

    assert %{available: true, models: ["gemini-4-neon"]} =
             Antigravity.status(program: exe, cache: true, ok_ttl_ms: 1)

    Process.sleep(10)
    on(dir, "session/new", [])

    assert %{available: true, models: ["gemini-4-neon"]} =
             Antigravity.status(program: exe, cache: true, timeout_ms: 100, err_ttl_ms: 1)

    # 5. Auth error clears stale last-good cache immediately.
    Process.sleep(10)

    on(dir, "session/new", [
      %{id: "@", error: %{code: -32_000, message: "Authentication required"}}
    ])

    assert %{available: false, models: [], reason: :unauthenticated} =
             Antigravity.status(program: exe, cache: true, err_ttl_ms: 1)
  end

  test "selects requested model on new and resumed sessions and rejects unavailable, errored, or substituted models",
       %{tmp_dir: tmp} do
    # New session: model + effort + plan mode in order before prompt
    opts = [
      %{
        id: "model",
        category: "model",
        currentValue: "gemini-4-hydrogen",
        options: [
          %{value: "gemini-4-hydrogen", name: "Hydrogen"},
          %{value: "gemini-4-neon", name: "Neon"}
        ]
      },
      %{
        id: "thought_level",
        category: "thought_level",
        currentValue: "Medium",
        options: [%{value: "Medium", name: "Medium"}, %{value: "High", name: "High"}]
      }
    ]

    selected =
      fake(tmp, "selected", [
        {"session/new",
         [
           %{
             id: "@",
             result: %{
               sessionId: "s1",
               modes: %{availableModes: [%{id: "default"}, %{id: "plan"}]},
               configOptions: opts
             }
           }
         ]},
        {"session/set_config_option",
         [
           %{
             id: "@",
             result: %{
               configOptions: [
                 %{id: "model", category: "model", currentValue: "gemini-4-neon"},
                 %{
                   id: "thought_level",
                   category: "thought_level",
                   currentValue: "Medium",
                   options: [%{value: "Medium", name: "Medium"}, %{value: "High", name: "High"}]
                 }
               ]
             }
           }
         ]},
        {"session/prompt", [ended("end_turn")]}
      ])

    assert [{:resume_id, _, 0}, {:done, %{stop_reason: :end_turn}}] =
             run_turn(selected,
               model: "gemini-4-neon",
               effort: "high",
               interaction_mode: :plan
             )

    assert Enum.map(lines(selected), & &1["method"]) == [
             "initialize",
             "session/new",
             "session/set_config_option",
             "session/set_config_option",
             "session/set_mode",
             "session/prompt"
           ]

    # Resumed session returning minimal %{} still selects model (falling back from -32601 to session/set_model).
    resumed_legacy =
      fake(tmp, "resumed_legacy", [
        {"session/load", [%{id: "@", result: %{}}]},
        {"session/set_config_option",
         [%{id: "@", error: %{code: -32_601, message: "Method not found"}}]},
        {"session/set_model", [%{id: "@", result: %{}}]},
        {"session/prompt", [ended("end_turn")]}
      ])

    assert [{:done, %{stop_reason: :end_turn}}] =
             run_turn(resumed_legacy,
               model: "gemini-4-neon",
               resume_id: HarnessIO.session_id("s1", ["acp"])
             )

    assert Enum.map(lines(resumed_legacy), & &1["method"]) == [
             "initialize",
             "session/load",
             "session/set_config_option",
             "session/set_model",
             "session/prompt"
           ]

    assert %{"sessionId" => "s1", "modelId" => "gemini-4-neon"} =
             sent(resumed_legacy, "session/set_model")

    # Unavailable model rejected before set_config_option
    unavail = fake(tmp, "unavail")

    assert {:error, %Helyx.ProviderError{provider: "antigravity", kind: "model_unavailable"}} =
             connect(unavail, model: "not-offered")

    assert sent_msg(unavail, "session/set_config_option") == nil

    # RPC error on set_config_option fails init cleanly
    rejected =
      fake(tmp, "rejected", [
        {"session/set_config_option",
         [%{id: "@", error: %{code: -32_602, message: "model not permitted"}}]}
      ])

    assert {:error,
            %Helyx.ProviderError{provider: "antigravity", kind: "session/set_config_option"}} =
             connect(rejected, model: "gemini-4-neon")

    # Silent substitution (agent replies with different currentValue) fails init cleanly
    substituted =
      fake(tmp, "substituted", [
        {"session/set_config_option",
         [
           %{
             id: "@",
             result: %{
               configOptions: [
                 %{id: "model", category: "model", currentValue: "gemini-4-hydrogen"}
               ]
             }
           }
         ]}
      ])

    assert {:error, %Helyx.ProviderError{provider: "antigravity", kind: "model_not_selected"}} =
             connect(substituted, model: "gemini-4-neon")

    # Empty {} reply without model confirmation fails init cleanly
    unconfirmed =
      fake(tmp, "unconfirmed", [{"session/set_config_option", [%{id: "@", result: %{}}]}])

    assert {:error, %Helyx.ProviderError{provider: "antigravity", kind: "model_not_selected"}} =
             connect(unconfirmed, model: "gemini-4-neon")

    # Model switch that drops thought_level skips stale effort step instead of sending invalid option
    no_effort_after_switch =
      fake(tmp, "no_effort_after_switch", [
        {"session/new", [%{id: "@", result: %{sessionId: "s1", configOptions: opts}}]},
        {"session/set_config_option",
         [
           %{
             id: "@",
             result: %{
               configOptions: [%{id: "model", category: "model", currentValue: "gemini-4-neon"}]
             }
           }
         ]},
        {"session/prompt", [ended("end_turn")]}
      ])

    assert [{:resume_id, _, 0}, {:done, %{stop_reason: :end_turn}}] =
             run_turn(no_effort_after_switch, model: "gemini-4-neon", effort: "high")

    assert Enum.map(lines(no_effort_after_switch), & &1["method"]) == [
             "initialize",
             "session/new",
             "session/set_config_option",
             "session/prompt"
           ]

    # Subsequent effort reply that reverts model is caught and fails init
    effort_reverts =
      fake(tmp, "effort_reverts", [
        {"session/new", [%{id: "@", result: %{sessionId: "s1", configOptions: opts}}]},
        {"session/set_config_option",
         [
           %{
             id: "@",
             result: %{
               configOptions: [
                 %{id: "model", category: "model", currentValue: "@V"},
                 %{
                   id: "thought_level",
                   category: "thought_level",
                   currentValue: "Medium",
                   options: [%{value: "High", name: "High"}]
                 }
               ]
             }
           }
         ]}
      ])

    # First set_config_option gets value="gemini-4-neon" (confirmed), second gets value="High" (reverts model!)
    assert {:error, %Helyx.ProviderError{provider: "antigravity", kind: "model_not_selected"}} =
             connect(effort_reverts, model: "gemini-4-neon", effort: "high")

    # config_option_update during session/set_mode reverting confirmed model fails init before prompt
    mode_reverts =
      fake(tmp, "mode_reverts", [
        {"session/set_mode",
         [
           update(%{
             sessionUpdate: "config_option_update",
             configOptions: [
               %{id: "model", category: "model", currentValue: "gemini-4-hydrogen"}
             ]
           }),
           %{id: "@", result: %{}}
         ]}
      ])

    assert {:error, %Helyx.ProviderError{provider: "antigravity", kind: "model_not_selected"}} =
             connect(mode_reverts, model: "gemini-4-neon", interaction_mode: :plan)
  end

  test "plan mode selects plan and resume loads session without replay", %{tmp_dir: tmp} do
    plan = fake(tmp, "plan")
    {:ok, state} = connect(plan, interaction_mode: :plan)
    close(state)
    assert %{"sessionId" => "s1", "modeId" => "plan"} = sent(plan, "session/set_mode")

    resume =
      fake(tmp, "resume", [
        {"session/load", [chunk("agent_message_chunk", "old"), %{id: "@", result: nil}]},
        {"session/prompt", [ended("end_turn")]}
      ])

    assert [{:done, %{stop_reason: :end_turn}}] =
             run_turn(resume, resume_id: HarnessIO.session_id("s1", ["acp"]))

    assert %{"sessionId" => "s1"} = sent(resume, "session/load")
    assert sent_msg(resume, "session/new") == nil

    # Resuming a session stuck in plan mode with interaction_mode: :default resets to default mode.
    leave_plan =
      fake(tmp, "leave_plan", [
        {"session/load",
         [
           %{
             id: "@",
             result: %{
               modes: %{
                 currentModeId: "plan",
                 availableModes: [%{id: "default"}, %{id: "plan"}]
               }
             }
           }
         ]},
        {"session/prompt", [ended("end_turn")]}
      ])

    assert [{:done, %{stop_reason: :end_turn}}] =
             run_turn(leave_plan,
               resume_id: HarnessIO.session_id("s1", ["acp"]),
               interaction_mode: :default
             )

    assert %{"sessionId" => "s1", "modeId" => "default"} = sent(leave_plan, "session/set_mode")

    # Resuming a session stuck in plan mode via configOptions also exits plan mode.
    leave_plan_cfg =
      fake(tmp, "leave_plan_cfg", [
        {"session/load",
         [
           %{
             id: "@",
             result: %{
               configOptions: [
                 %{
                   id: "mode",
                   category: "mode",
                   currentValue: "plan",
                   options: [%{value: "default", name: "Default"}, %{value: "plan", name: "Plan"}]
                 }
               ]
             }
           }
         ]},
        {"session/set_config_option",
         [
           %{
             id: "@",
             result: %{
               configOptions: [%{id: "model", category: "model", currentValue: "m"}]
             }
           }
         ]},
        {"session/prompt", [ended("end_turn")]}
      ])

    assert [{:done, %{stop_reason: :end_turn}}] =
             run_turn(leave_plan_cfg,
               resume_id: HarnessIO.session_id("s1", ["acp"]),
               interaction_mode: :default
             )

    assert Enum.any?(
             lines(leave_plan_cfg),
             &match?(
               %{
                 "method" => "session/set_config_option",
                 "params" => %{"configId" => "mode", "value" => "default"}
               },
               &1
             )
           )

    # Failed session/set_mode fails initialization cleanly instead of continuing in the wrong mode.
    bad_mode =
      fake(tmp, "bad_mode", [
        {"session/set_mode", [%{id: "@", error: %{code: -32_602, message: "mode rejected"}}]}
      ])

    assert {:error, %Helyx.ProviderError{provider: "antigravity", kind: "session/set_mode"}} =
             connect(bad_mode, interaction_mode: :plan)

    # Partial pending rawInput merges with in_progress (without repeating earlier keys);
    # final rawOutput wins over earlier in_progress content; late update after completed does not re-open.
    merged_prompt = [
      update(%{
        sessionUpdate: "tool_call",
        toolCallId: "c2",
        kind: "execute",
        title: "Run",
        status: "pending",
        rawInput: %{cwd: "/tmp"}
      }),
      update(%{
        sessionUpdate: "tool_call_update",
        toolCallId: "c2",
        status: "in_progress",
        rawInput: %{command: "pwd"},
        content: [%{type: "content", content: %{text: "Running..."}}]
      }),
      update(%{
        sessionUpdate: "tool_call_update",
        toolCallId: "c2",
        status: "completed",
        rawOutput: %{output: "/tmp\n"}
      }),
      update(%{
        sessionUpdate: "tool_call_update",
        toolCallId: "c2",
        status: "in_progress",
        rawInput: %{command: "stale"}
      }),
      ended("end_turn")
    ]

    merged = fake(tmp, "merged_tool", [{"session/prompt", merged_prompt}])

    expected_call = %Message.ToolCall{
      id: "c2",
      name: "execute",
      arguments: %{"cwd" => "/tmp", "command" => "pwd", "title" => "Run"}
    }

    assert [
             {:resume_id, _, 0},
             {:tool_call, ^expected_call},
             {:tool_result, "c2", {:ok, "/tmp\n"}},
             {:done, %{stop_reason: :end_turn}}
           ] = run_turn(merged)
  end

  test "permissions: supervised allow/deny, auto-allow, interrupt, and close", %{tmp_dir: tmp} do
    # fetch is not auto-allowed under auto_accept_edits; edit is not auto-allowed in plan mode even under full_access.
    fetch_ask = %{
      id: 9,
      method: "session/request_permission",
      params: %{
        sessionId: "s1",
        toolCall: %{toolCallId: "f1", title: "Fetch", kind: "fetch"},
        options: [%{optionId: "yes", kind: "allow_once"}, %{optionId: "no", kind: "reject_once"}]
      }
    }

    fetch_dir = fake(tmp, "fetch_ask", [{"session/prompt", [fetch_ask]}])
    {_from, actions, state} = start_turn(fetch_dir, permission_mode: :auto_accept_edits)
    {actions, state} = pump(Antigravity, state, actions, &approval?/1)
    assert List.last(events(actions)) == {:approval, "9", "f1"}
    close(state)

    # Pending edit followed by id-only permission request still asks in plan mode under full_access.
    plan_edit_pending =
      update(%{
        sessionUpdate: "tool_call",
        toolCallId: "e1",
        title: "Edit",
        kind: "edit",
        status: "pending",
        rawInput: %{path: "a.ex"}
      })

    plan_edit_ask = %{
      id: 10,
      method: "session/request_permission",
      params: %{
        sessionId: "s1",
        toolCall: %{toolCallId: "e1"},
        options: [%{optionId: "yes", kind: "allow_once"}, %{optionId: "no", kind: "reject_once"}]
      }
    }

    plan_edit_dir =
      fake(tmp, "plan_edit_ask", [{"session/prompt", [plan_edit_pending, plan_edit_ask]}])

    {_from, actions, state} =
      start_turn(plan_edit_dir, permission_mode: :full_access, interaction_mode: :plan)

    {actions, state} = pump(Antigravity, state, actions, &approval?/1)
    assert List.last(events(actions)) == {:approval, "10", "e1"}
    close(state)

    # Auto-approved permission request still preserves tool call details before completion.
    auto_perm = %{
      id: 11,
      method: "session/request_permission",
      params: %{
        sessionId: "s1",
        toolCall: %{
          toolCallId: "a1",
          kind: "execute",
          title: "Echo",
          rawInput: %{command: "echo hi"}
        },
        options: [%{optionId: "yes", kind: "allow_once"}]
      }
    }

    auto_done =
      update(%{
        sessionUpdate: "tool_call_update",
        toolCallId: "a1",
        status: "completed",
        rawOutput: "hi\n"
      })

    auto_dir =
      fake(tmp, "auto_details", [
        {"session/prompt", [auto_perm]},
        {"reply.11", [auto_done, ended("end_turn")]}
      ])

    auto_call = %Message.ToolCall{
      id: "a1",
      name: "execute",
      arguments: %{"command" => "echo hi", "title" => "Echo"}
    }

    assert [
             {:resume_id, _, 0},
             {:tool_call, ^auto_call},
             {:tool_result, "a1", {:ok, "hi\n"}},
             {:done, %{stop_reason: :end_turn}}
           ] = run_turn(auto_dir, permission_mode: :full_access)

    reply = [update(tool("completed", %{sessionUpdate: "tool_call_update"})), ended("end_turn")]

    for {label, decision, option} <- [{"allow", :allow, "yes"}, {"deny", {:deny, "no"}, "no"}] do
      {dir, ev, state} = open_approval(tmp, "sup_" <> label, [{"reply.7", reply}])
      assert List.last(ev) == {:approval, "7", "c1"}, label
      {_from, replies, state} = ask(state, {:approval, "t1", "7", decision})
      assert match?([{:reply, _, :ok}], replies), label
      {actions, state} = pump(Antigravity, state, [], &ended?/1)
      assert match?({:done, _}, List.last(events(actions))), label
      close(state)
      assert outcome(dir, 7) == %{"outcome" => "selected", "optionId" => option}, label
    end

    full =
      fake(tmp, "full", [
        {"session/prompt", [update(tool("pending")), @asking]},
        {"reply.7", [ended("end_turn")]}
      ])

    refute Enum.any?(run_turn(full), &match?({:approval, _, _}, &1))
    assert %{"optionId" => "yes"} = outcome(full, 7)

    {intr, _ev, state} = open_approval(tmp, "intr", [{"session/cancel", [ended("cancelled")]}])
    {from, [], state} = ask(state, {:interrupt, "t1"})
    {actions, state} = pump(Antigravity, state, [], replied?(from))

    assert [
             {:tool_result, "c1", {:error, _}},
             {:error, %Helyx.ProviderError{kind: "cancelled"}}
           ] = events(actions)

    close(state)
    assert %{"outcome" => "cancelled"} = outcome(intr, 7)
    assert %{"sessionId" => "s1"} = sent(intr, "session/cancel")

    {closing, _ev, state} = open_approval(tmp, "close")
    close(state)
    assert %{"outcome" => "cancelled"} = outcome(closing, 7)
  end
end
