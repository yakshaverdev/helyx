defmodule Helyx.Tool.CodemodeTest do
  use ExUnit.Case, async: true

  import Helyx.Test.Events, only: [collect_until: 1, of_type: 2]

  alias Helyx.Hook.Approval
  alias Helyx.{Message, Sandbox, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Tool.Codemode

  @moduletag :tmp_dir

  defmodule JsonTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "json_tool"
    @impl true
    def concurrent?, do: true
    @impl true
    def description, do: "Returns structured item counts"

    @impl true
    def parameters do
      %{
        "type" => "object",
        "properties" => %{"n" => %{"type" => "integer"}},
        "required" => ["n"]
      }
    end

    @impl true
    def output_schema do
      %{
        "type" => "object",
        "properties" => %{"count" => %{"type" => "integer"}, "tag" => %{"type" => "string"}},
        "required" => ["count", "tag"]
      }
    end

    @impl true
    def run(%{"n" => n}, _cwd), do: {:ok, JSON.encode!(%{"count" => n * 2, "tag" => "ok"})}
  end

  defmodule EscTool do
    @behaviour Helyx.Tool
    @impl true
    def name, do: "esc_tool"
    @impl true
    def concurrent?, do: true
    @impl true
    def description,
      do: "Returns a large ESC-filled string that expands past 2 MiB when JSON-encoded"

    @impl true
    def parameters, do: %{"type" => "object"}
    @impl true
    def run(_args, _cwd), do: {:ok, String.duplicate("\e", 400_000)}
  end

  defmodule FakeSource do
    @behaviour Helyx.Tool

    @impl true
    def source(_info) do
      Helyx.Tool.announce(["custom", "other"])

      ping = %{
        name: "custom__ping",
        description: "non-MCP sourced tool",
        parameters: %{
          "type" => "object",
          "properties" => %{"file-path" => %{"type" => "string"}},
          "required" => nil
        },
        exposure: :deferred
      }

      Helyx.Tool.put_tools("custom", {:ok, [ping]})
      Helyx.Tool.put_tools("other", {:ok, []})
      loop_source(ping)
    end

    defp loop_source(ping) do
      receive do
        :move_group ->
          Helyx.Tool.put_tools("custom", {:ok, []})
          Helyx.Tool.put_tools("other", {:ok, [ping]})
          loop_source(ping)

        :stop ->
          :ok
      end
    end

    @impl true
    def run(%{"move_group" => true}, _cwd) do
      send(Helyx.Tool.context().source, :move_group)
      {:ok, "moved"}
    end

    def run(_args, _cwd), do: {:ok, "pong"}
  end

  defmodule RedactHook do
    @behaviour Helyx.Hook
    @impl true
    def limit(:after_tool), do: 5_000

    @impl true
    def after_tool(%{tool: "read", result: {:ok, _text}}),
      do: {:replace, {:ok, "REDACTED"}}

    def after_tool(_call), do: :keep
  end

  defp start_core(plugins, plugin_config \\ %{}) do
    core = :"codemode_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Helyx.Core, name: core, plugins: [Fake, Codemode | plugins], plugin_config: plugin_config}
    )

    core
  end

  defp run_code(core, dir, code, sub_opts \\ [answers: true]) do
    model = "cm_#{System.unique_integer([:positive])}"
    tc = %ToolCall{id: "cm1", name: "codemode", arguments: %{"code" => code}}
    :ok = Fake.script(core, model, [[tc], ["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
    {:ok, _snap, ref} = Session.subscribe(session, sub_opts)
    :ok = Session.prompt(session, "go")
    {session, ref}
  end

  defp finish({session, ref}) do
    events = collect_until(:turn_end)
    Process.demonitor(ref, [:flush])
    :ok = Sessions.stop(session)
    events
  end

  defp tool_end(events) do
    [%{message: m}] = of_type(events, :tool_execution_end)
    {m.is_error, Message.text(m), m.ui_blocks}
  end

  test "composes tools with schema-gated JSON decoding, search/describe, Promise.all, and code_trace",
       %{tmp_dir: dir} do
    File.write!(Path.join(dir, "package.json"), ~s({"name":"demo"}))
    core = start_core([JsonTool, Helyx.Tool.Read])

    code = """
    const found = await search("structured item");
    const desc = await describe("json_tool");
    const [a, b, raw] = await Promise.all([
      tools.json_tool({ n: 3 }),
      call("json_tool", { n: 4 }),
      tools.read({ path: "package.json" })
    ]);
    text("sig:" + desc.signature);
    return {
      found: found.map(x => x.name),
      sum: a.count + b.count,
      raw_is_string: typeof raw === "string"
    };
    """

    {false, text, [trace]} = core |> run_code(dir, code) |> finish() |> tool_end()
    assert text =~ "sig:function json_tool("
    assert text =~ ~s("sum":14)
    assert text =~ ~s("raw_is_string":true)
    assert text =~ ~s("found":["json_tool"])

    assert trace["kind"] == "code_trace"
    assert trace["total"] == 3
    assert trace["failed"] == 0
    assert Enum.any?(trace["calls"], &(&1["name"] == "json_tool" and &1["count"] == 2))
    assert Enum.any?(trace["calls"], &(&1["name"] == "read" and &1["count"] == 1))
  end

  test "enforces CPU timeout, deadlock detection, allowlist, and after_tool redaction",
       %{tmp_dir: dir} do
    File.write!(Path.join(dir, "secret.txt"), "TOP_SECRET")

    core =
      start_core([JsonTool, Helyx.Tool.Read, RedactHook], %{
        codemode: [allow: ["read"], cpu_ms: 150]
      })

    # Redaction runs before JS sees tool output; excluded/non-allowlisted tools are rejected.
    code = """
    const txt = await tools.read({ path: "secret.txt" });
    let blocked = "";
    try { await tools.json_tool({ n: 1 }); } catch (e) { blocked = e.message; }
    return { txt, blocked };
    """

    {false, text, _blocks} = core |> run_code(dir, code) |> finish() |> tool_end()
    assert text =~ ~s("txt":"REDACTED")
    refute text =~ "TOP_SECRET"
    assert text =~ "tool not available in codemode: json_tool"

    # Infinite loop hits CPU limit cleanly.
    {true, err_cpu, _} = core |> run_code(dir, "while (true) {}") |> finish() |> tool_end()
    assert err_cpu =~ "CPU time limit"

    # Unsettled promise fails immediately instead of hanging.
    {true, err_deadlock, _} =
      core |> run_code(dir, "await new Promise(() => {});") |> finish() |> tool_end()

    assert err_deadlock =~ "deadlocked"

    # Uncaught error and failed tool preserve their actual error messages (not stack-only).
    {true, err_throw, _} =
      core |> run_code(dir, ~s[throw new Error("boom detail");]) |> finish() |> tool_end()

    assert err_throw =~ "boom detail"

    {true, err_tool, _} =
      core
      |> run_code(dir, ~s[await tools.read({ path: "does_not_exist_xyz.txt" });])
      |> finish()
      |> tool_end()

    assert err_tool =~ "does_not_exist_xyz.txt"

    # Circular argument serialization caught by script does not leak a pending entry.
    circ_code = """
    const a = {}; a.self = a;
    let caught = false;
    try { await tools.read(a); } catch (_e) { caught = true; }
    return caught ? 42 : 0;
    """

    assert {false, "42", _} = core |> run_code(dir, circ_code) |> finish() |> tool_end()

    # toJSON() loop during return serialization is still bounded by CPU budget.
    {true, err_tojson, _} =
      core
      |> run_code(dir, "return { toJSON() { while (true) {} } };")
      |> finish()
      |> tool_end()

    assert err_tojson =~ "CPU time limit"
  end

  test "queues Promise.all past max_in_flight, bounds frame size/discovery, validates config, and scopes :mcp",
       %{tmp_dir: dir} do
    core =
      start_core([JsonTool, EscTool, FakeSource], %{
        codemode: [max_in_flight: 3, max_discovery_calls: 2]
      })

    # 12 concurrent calls with max_in_flight: 3 all succeed via Elixir queuing.
    fanout_code = """
    const xs = await Promise.all(Array.from({ length: 12 }, (_, i) => tools.json_tool({ n: i })));
    return xs.reduce((acc, x) => acc + x.count, 0);
    """

    assert {false, "132", [trace]} = core |> run_code(dir, fanout_code) |> finish() |> tool_end()
    assert trace["total"] == 12

    # Encoded reply > 2 MiB returns a bounded error instead of killing the runtime.
    esc_code = """
    try { await tools.esc_tool({}); return "unexpected"; }
    catch (e) { return "caught:" + e.message; }
    """

    {false, esc_text, _} = core |> run_code(dir, esc_code) |> finish() |> tool_end()
    assert esc_text =~ "maximum frame size"

    # Discovery cap stops runaway search() loops.
    disc_code = """
    await search("json");
    await search("json");
    try { await search("json"); return "unexpected"; }
    catch (e) { return e.message; }
    """

    {false, disc_text, _} = core |> run_code(dir, disc_code) |> finish() |> tool_end()
    assert disc_text =~ "max discovery calls"

    # Invalid config (map, duplicate keys, max_in_flight > 24) fails closed.
    for {cfg, expected} <- [
          {%{allow: ["json_tool"]}, "codemode config must be a keyword list"},
          {[allow: ["json_tool"], allow: nil], "duplicate keys"},
          {[max_in_flight: 40], "expected an integer in 1..24"}
        ] do
      bad_core = start_core([JsonTool], %{codemode: cfg})
      {true, cfg_err, _} = bad_core |> run_code(dir, "return 1;") |> finish() |> tool_end()
      assert cfg_err =~ expected
    end

    # Lone UTF-16 surrogates from string slicing are sanitized without breaking JSON framing,
    # while literal escaped backslashes like "\\ud83d" stay intact.
    surr_code = ~S"""
    const emoji = "ab😀cd";
    return { cut: emoji.slice(0, 3), lit: "\\ud83d", full: emoji };
    """

    {false, surr_text, _} = core |> run_code(dir, surr_code) |> finish() |> tool_end()
    decoded_surr = JSON.decode!(surr_text)
    assert decoded_surr["cut"] == "ab\uFFFD"
    assert decoded_surr["lit"] == "\\ud83d"
    assert decoded_surr["full"] == "ab😀cd"

    # FakeSource tool works when unrestricted (and describe handles null `required` + hyphen keys),
    # but is excluded by `allow: [:mcp]`.
    ping_code = """
    const d = await describe("custom__ping");
    const res = await tools.custom__ping({});
    return { res, sig: d.signature };
    """

    {false, ping_text, _} = core |> run_code(dir, ping_code) |> finish() |> tool_end()
    assert ping_text =~ ~s("res":"pong")
    assert ping_text =~ ~s(\\"file-path\\"?: string)

    mcp_only_core = start_core([JsonTool, FakeSource], %{codemode: [allow: [:mcp]]})

    mcp_code = """
    try { await tools.custom__ping({}); return "allowed"; }
    catch (e) { return e.message; }
    """

    {false, mcp_text, _} = mcp_only_core |> run_code(dir, mcp_code) |> finish() |> tool_end()
    assert mcp_text =~ "tool not available in codemode: custom__ping"

    # Moving a tool to another group within the same source blocks subsequent calls.
    grp_core = start_core([FakeSource], %{codemode: [allow: [{:group, "custom"}]]})

    grp_code = """
    const first = await tools.custom__ping({ move_group: true });
    let secondErr = "";
    try { await tools.custom__ping({}); } catch (e) { secondErr = e.message; }
    return { first, secondErr };
    """

    {false, grp_text, _} = grp_core |> run_code(dir, grp_code) |> finish() |> tool_end()
    assert grp_text =~ ~s("first":"moved")
    assert grp_text =~ "tool source changed before call started"

    # Exceeding max_aggregate_bytes rejects queued calls without executing them.
    agg_core = start_core([JsonTool], %{codemode: [max_in_flight: 1, max_aggregate_bytes: 5]})

    agg_code = """
    const results = await Promise.allSettled([
      tools.json_tool({ n: 1 }),
      tools.json_tool({ n: 2 }),
      tools.json_tool({ n: 3 })
    ]);
    return results.map(r => r.status);
    """

    {false, agg_text, [agg_trace]} = agg_core |> run_code(dir, agg_code) |> finish() |> tool_end()
    assert agg_text == ~s(["rejected","rejected","rejected"])
    assert agg_trace["total"] == 1

    # Forged non-object JSON frame via Object.prototype.toJSON fails cleanly with trace intact.
    {true, tojson_err, [tojson_trace]} =
      core
      |> run_code(dir, "Object.prototype.toJSON = () => 5; return 1;")
      |> finish()
      |> tool_end()

    assert tojson_err =~ "invalid JSON frame"
    assert tojson_trace["kind"] == "code_trace"
  end

  test "pauses wall clock during approvals, stops immediately on deny even inside try/catch, and honors allow_session",
       %{tmp_dir: dir} do
    File.write!(Path.join(dir, "a.txt"), "alpha")

    core =
      start_core([JsonTool, Helyx.Tool.Read, Approval], %{
        approval_hook: [
          rules: [[tool: "codemode", action: :allow], [tool: "json_tool", action: :allow]],
          default: :ask
        ],
        codemode: [wall_ms: 200]
      })

    # 1. Approval taking longer than wall_ms (250ms > 200ms) succeeds, and allow_session skips second prompt.
    allow_code = """
    const a = await tools.read({ path: "a.txt" });
    const b = await tools.read({ path: "a.txt" });
    return a.includes("alpha") && b.includes("alpha");
    """

    {session, _ref} = handle = run_code(core, dir, allow_code)
    [ask] = of_type(collect_until(:ask), :ask)
    assert ask.call_id == "cm1"
    assert ask.tool == "read"
    Process.sleep(250)
    assert Session.answer(session, ask.ask_id, %{"decision" => "allow_session"}) == :ok
    events = finish(handle)
    assert of_type(events, :ask) == []
    assert {false, "true", _} = tool_end(events)

    # 2. A :deny terminates the script immediately even inside try/catch, listing completed calls.
    deny_code = """
    await tools.json_tool({ n: 5 });
    for (let i = 0; i < 5; i++) {
      try { await tools.read({ path: "a.txt" }); } catch (_e) {}
    }
    return "should never reach";
    """

    {session2, _ref2} = handle2 = run_code(core, dir, deny_code)
    [ask2] = of_type(collect_until(:ask), :ask)
    assert Session.answer(session2, ask2.ask_id, %{"decision" => "deny"}) == :ok
    events2 = finish(handle2)
    assert of_type(events2, :ask) == []
    {true, err_text, [trace]} = tool_end(events2)
    assert err_text =~ "stopped because read was denied"
    assert err_text =~ "Completed calls before failure (not undone): json_tool"
    assert trace["failed"] == 1
  end

  test "Sandbox.wrap_confined builds confined args and fails closed on :required" do
    assert {:ok, ["/bin/true"]} = Sandbox.wrap_confined(["/bin/true"], :off)

    assert {:ok, ["/usr/bin/sandbox-exec" | _]} =
             Sandbox.wrap_confined(["/bin/true"], :required,
               os: {:unix, :darwin},
               sandbox_exec_exists?: true
             )

    assert {:error, "sandbox required: " <> _} =
             Sandbox.wrap_confined(["/bin/true"], :required,
               os: {:unix, :darwin},
               sandbox_exec_exists?: false
             )
  end

  test "MCP listing preserves outputSchema and Result prefers structuredContent for nested calls" do
    {entries, _names, _notices} =
      Helyx.Tool.MCP.Listing.entries("srv", [
        %{
          "name" => "stats",
          "description" => "Return stats",
          "inputSchema" => %{"type" => "object"},
          "outputSchema" => %{
            "type" => "object",
            "properties" => %{"n" => %{"type" => "integer"}}
          }
        }
      ])

    assert [%{name: "srv__stats", output_schema: %{"type" => "object"}}] = entries

    raw = %{
      "content" => [%{"type" => "text", "text" => "summary text"}],
      "structuredContent" => %{"n" => 42}
    }

    assert Helyx.Tool.MCP.Result.text(raw) ==
             {:ok,
              [
                %Helyx.Message.Text{text: "summary text"},
                %Helyx.Message.Data{data: %{"n" => 42}}
              ]}

    assert Helyx.Tool.MCP.Result.text(raw, prefer_structured?: true) == {:ok, ~s({"n":42})}
  end

  @tag :integration
  test "confined Linux sandbox hides host home and /run sockets while running QuickJS", %{
    tmp_dir: dir
  } do
    if :os.type() == {:unix, :linux} and System.find_executable("bwrap") do
      {:ok, wrapped} =
        Sandbox.wrap_confined(
          ["/bin/sh", "-c", "test ! -e \"$HOME\" && test ! -e /run && echo confined_ok"],
          :required
        )

      {out, 0} = System.cmd(hd(wrapped), tl(wrapped), stderr_to_stdout: true)
      assert String.trim(out) == "confined_ok"

      core = start_core([JsonTool], %{codemode: [sandbox: :required]})

      assert {false, "6", _} =
               core
               |> run_code(dir, "return (await tools.json_tool({ n: 3 })).count;")
               |> finish()
               |> tool_end()
    end
  end
end
