defmodule Helyx.Tool.MCP.StartTest do
  # MCP server startup, listing, relisting, and failure isolation via `Helyx.Test.MCPStub`.
  # Tests mutate `:helyx_plugins` app env, so this module stays `async: false`.
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag :tmp_dir

  import Helyx.Test.MCPStub, only: [config: 2, log: 1, server: 2, tool: 1, tool: 2]

  alias Helyx.Event
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Session.ToolRegistry
  alias Helyx.Test.OSHelpers

  @wait_ms 1_500
  @load_ms 20_000

  setup %{tmp_dir: dir} do
    prev = Application.get_env(:helyx_plugins, :mcp_config)

    on_exit(fn ->
      Application.put_env(:helyx_plugins, :mcp_config, prev)
      Enum.each([:mcp_wait_ms, :mcp_watchdog_exe], &Application.delete_env(:helyx_plugins, &1))
    end)

    Application.put_env(:helyx_plugins, :mcp_wait_ms, @wait_ms)
    core = :"core_#{System.unique_integer([:positive])}"
    spec = {Helyx.Core, name: core, plugins: [Fake, Helyx.Tool.ToolSearch, Helyx.Tool.MCP]}
    start_supervised!(spec, id: core)
    %{core: core, dir: dir}
  end

  defp start(%{core: core, dir: dir}, spec, script \\ []) do
    path = if is_binary(spec), do: spec, else: config(dir, spec)
    Application.put_env(:helyx_plugins, :mcp_config, path)
    model = "mcp_#{System.unique_integer([:positive])}"
    :ok = Fake.script(core, model, if(script == [], do: [], else: script ++ [["Done."]]))
    {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    session
  end

  defp view(session), do: ToolRegistry.view(:sys.get_state(Session.pid(session)).registry, [])

  defp wait_until(fun, until \\ System.monotonic_time(:millisecond) + @load_ms) do
    cond do
      value = fun.() -> value
      System.monotonic_time(:millisecond) >= until -> nil
      true -> Process.sleep(20) && wait_until(fun, until)
    end
  end

  defp group(session, name, done? \\ &(&1 != :starting)) do
    wait_until(fn ->
      group = Enum.find(view(session).groups, &(&1.group == name))
      if group && done?.(group.state), do: group
    end)
  end

  defp names(session), do: view(session).entries |> Enum.map(& &1.name) |> Enum.sort()

  defp results(count) do
    for _ <- 1..count do
      assert_receive {:helyx_event, %Event{type: :tool_execution_end, data: %{message: msg}}}
      {msg.is_error, Helyx.Message.text(msg)}
    end
  end

  defp search_and_call(name, args) do
    [
      [%ToolCall{id: "s_#{name}", name: "tool_search", arguments: %{"query" => name}}],
      [%ToolCall{id: "c_#{name}", name: name, arguments: args}]
    ]
  end

  defp notices do
    receive do
      {:helyx_event, %Event{type: :notice, data: %{text: text}}} -> [text | notices()]
    after
      0 -> []
    end
  end

  test "lists tools, isolates env, answers requests, relists, and fails bad servers", ctx do
    System.put_env("HELYX_MCP_TEST_SECRET", "s")
    on_exit(fn -> System.delete_env("HELYX_MCP_TEST_SECRET") end)
    log_path = Path.join(ctx.dir, "s.log")
    task_only = tool("job", %{"execution" => %{"taskSupport" => "required"}})

    s_spec = %{
      "pages" => [
        [tool("changed"), tool("alpha"), tool("bad", %{"execution" => "x"})],
        [tool("beta"), task_only, %{"name" => 7}, "x"]
      ],
      "relist" => [[tool("changed"), tool("fresh")]],
      "env" => ["PATH", "STUB_X", "HELYX_MCP_TEST_SECRET"],
      "requests" => [
        %{"jsonrpc" => "2.0", "id" => "p1", "method" => "ping"},
        %{"jsonrpc" => "2.0", "id" => "s1", "method" => "sampling/createMessage", "params" => %{}}
      ],
      "log" => log_path
    }

    servers = %{
      "s" => Map.put(server(ctx.dir, s_spec), "env", %{"STUB_X" => "x"}),
      "dup" => server(ctx.dir, %{"pages" => [[tool("a.b"), tool("a_b")]]}),
      "hang" => server(ctx.dir, %{"pages" => [[tool("changed")]], "relist" => nil}),
      "cursor" => server(ctx.dir, %{"pages" => [[tool("echo")]], "cursor" => 5}),
      "ver" => server(ctx.dir, %{"version" => "1999-01-01"}),
      "exit" => %{"command" => "/bin/sh", "args" => ["-c", "exit 3"]}
    }

    script = search_and_call("s__changed", %{}) ++ search_and_call("hang__changed", %{})
    session = start(ctx, servers, script)

    for {name, count} <- [{"s", 4}, {"dup", 1}, {"hang", 1}],
        do: assert(%{state: :ready, tools: ^count} = group(session, name))

    assert names(session) == ~w(dup__a_b hang__changed s__alpha s__bad s__beta s__changed)

    for {name, expected} <- [
          {"cursor", "tools/list: a nextCursor that is not a string"},
          {"ver", "initialize: a protocol version that Helyx does not speak"}
        ],
        do: assert(%{state: {:error, ^expected}} = group(session, name))

    assert %{state: {:error, _reason}} = group(session, "exit")

    seen = notices()
    assert "MCP server s: 1 tools were left out: they need tasks" in seen
    assert Enum.any?(seen, &(&1 =~ "dup__a_b"))

    {entries, answers} =
      wait_until(fn ->
        entries = log(log_path)
        by_id = for %{"id" => id} = msg <- entries, into: %{}, do: {id, msg}
        if by_id["p1"] && by_id["s1"], do: {entries, by_id}
      end)

    assert env = Enum.find_value(entries, & &1["env"])
    assert env["STUB_X"] == "x" and env["HELYX_MCP_TEST_SECRET"] == nil and is_binary(env["PATH"])
    assert answers["p1"]["result"] == %{}
    assert answers["s1"]["error"]["code"] == -32_601

    # Trigger list_changed on both servers: `s` relists, while `hang` times out at the bound.
    :ok = Session.prompt(session, "go")
    assert [{false, _}, {false, "ok"}, {false, _}, {false, "ok"}] = results(4)
    assert group(session, "s", fn _ -> "s__fresh" in names(session) end)
    assert %{tools: 2} = group(session, "s")

    assert %{state: {:error, "a listing of tools did not end in 1 s"}} =
             group(session, "hang", &match?({:error, _}, &1))
  end

  test "a refused config starts no server and gives one notice", ctx do
    path = config(ctx.dir, %{"s" => server(ctx.dir, %{})})
    File.chmod!(path, 0o622)
    session = start(ctx, path)

    assert_receive {:helyx_event, %Event{type: :notice, data: %{text: text}}}
    assert text =~ "is writable by others; no MCP server starts"
    assert view(session).groups == []
  end

  test "a stalled server fails alone at the bound while another lists and runs a call", ctx do
    pid_file = Path.join(ctx.dir, "stalled.pid")
    stall = Path.join(ctx.dir, "stall")
    File.write!(stall, "#!/bin/sh\necho $$ > #{pid_file}\nread x\n")
    File.chmod!(stall, 0o755)
    Application.put_env(:helyx_plugins, :mcp_watchdog_exe, %{"a" => stall})
    servers = %{"a" => server(ctx.dir, %{}), "b" => server(ctx.dir, %{})}
    session = start(ctx, servers, search_and_call("b__echo", %{"x" => 1}))

    # B is ready and runs calls while A is still starting.
    assert %{state: :ready} = group(session, "b")
    :ok = Session.prompt(session, "go")
    assert [{false, search}, {false, ~s(echo {"x":1})}] = results(2)
    assert search =~ "b__echo"
    assert %{state: :starting} = Enum.find(view(session).groups, &(&1.group == "a"))

    assert %{state: {:error, "did not start in 1 s"}} = group(session, "a")
    assert %{state: :ready} = group(session, "b")
    # Closing the port ends the stalled program at stdin EOF.
    assert OSHelpers.gone_within?(String.trim(File.read!(pid_file)))
  end
end
