defmodule Helyx.Tool.MCP.CallTest do
  # MCP tool calls: timeouts, abort, restart cap, and server isolation via `Helyx.Test.MCPStub`.
  # Tests mutate `:helyx_plugins` app env, so this module stays `async: false`.
  use ExUnit.Case, async: false

  @moduletag :integration
  @moduletag :tmp_dir

  import Helyx.Test.MCPStub, only: [config: 2, log: 1, server: 2, tool: 1]

  alias Helyx.Event
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Session
  alias Helyx.Session.ToolRegistry
  alias Helyx.Test.OSHelpers

  @call_ms 1_000
  @load_ms 20_000

  setup %{tmp_dir: dir} do
    prev = Application.get_env(:helyx_plugins, :mcp_config)

    on_exit(fn ->
      Application.put_env(:helyx_plugins, :mcp_config, prev)
      Application.delete_env(:helyx_plugins, :mcp_call_ms)
    end)

    core = :"core_#{System.unique_integer([:positive])}"
    spec = {Helyx.Core, name: core, plugins: [Fake, Helyx.Tool.ToolSearch, Helyx.Tool.MCP]}
    start_supervised!(spec, id: core)
    %{core: core, dir: dir, log: Path.join(dir, "stub.log")}
  end

  defp stub(ctx),
    do:
      server(ctx.dir, %{"pages" => [[tool("hang"), tool("echo"), tool("huge")]], "log" => ctx.log})

  defp start_ready(%{core: core, dir: dir}, servers, script, call_ms \\ @call_ms) do
    Application.put_env(:helyx_plugins, :mcp_call_ms, call_ms)
    Application.put_env(:helyx_plugins, :mcp_config, config(dir, servers))
    model = "mcp_#{System.unique_integer([:positive])}"
    :ok = Fake.script(core, model, script ++ [["Done."]])
    {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
    {:ok, _snapshot, _ref} = Session.subscribe(session)
    for name <- Map.keys(servers), do: assert(group(session, name))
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

  defp group(session, name, done? \\ &(&1 == :ready)) do
    wait_until(fn ->
      group = Enum.find(view(session).groups, &(&1.group == name))
      if group && done?.(group.state), do: group
    end)
  end

  defp call(name, args \\ %{}),
    do: [%ToolCall{id: "c#{System.unique_integer([:positive])}", name: name, arguments: args}]

  defp search(name), do: call("tool_search", %{"query" => name})

  defp results(count) do
    for _ <- 1..count do
      assert_receive {:helyx_event, %Event{type: :tool_execution_end, data: %{message: msg}}}
      {msg.is_error, Helyx.Message.text(msg)}
    end
  end

  defp starts(log), do: for(%{"start" => pid} <- log(log), do: Integer.to_string(pid))

  test "watchdog death isolates other servers; delivered calls reuse and timeouts restart", ctx do
    dead_log = Path.join(ctx.dir, "dead.log")

    script = [
      search("s__echo"),
      call("s__echo", %{"n" => 1}),
      call("s__echo", %{"n" => 2}),
      search("s__hang"),
      call("s__hang"),
      call("s__echo", %{"x" => 1})
    ]

    servers = %{"dead" => server(ctx.dir, %{"log" => dead_log}), "s" => stub(ctx)}
    session = start_ready(ctx, servers, script)

    [%{"parent" => watchdog}] = for %{"parent" => _} = line <- log(dead_log), do: line
    {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(watchdog)])
    assert %{state: {:error, _reason}} = group(session, "dead", &match?({:error, _}, &1))

    :ok = Session.prompt(session, "go")

    assert [_s1, {false, ~s(echo {"n":1})}, {false, ~s(echo {"n":2})}, _s2, hang, echo] =
             results(6)

    assert hang == {true, "timed out after 1 s; the call may have run"}
    assert echo == {false, ~s(echo {"x":1})}

    # Exactly two starts proves delivered calls reused `old` and only the timeout restarted.
    assert [old, new] = starts(ctx.log)
    refute OSHelpers.os_alive?(old)
    assert OSHelpers.os_alive?(new)
    cancels = for %{"method" => _} = m <- log(ctx.log), do: m
    assert [%{"params" => %{"requestId" => _id}}] = cancels

    # Oversized server line fails the in-flight call with the exact server failure reason.
    huge_session =
      start_ready(ctx, %{"h" => stub(ctx)}, [search("h__huge"), call("h__huge")], 5_000)

    :ok = Session.prompt(huge_session, "go")
    assert [_s_huge, {true, huge_err}] = results(2)
    assert huge_err =~ "the MCP server ended during the call: a line over"
  end

  test "an abort stops the server's group before it returns, and the server starts again", ctx do
    session = start_ready(ctx, %{"s" => stub(ctx)}, [search("s__hang"), call("s__hang")], 60_000)
    :ok = Session.prompt(session, "go")
    assert [_search] = results(1)
    # Wait for the hang call to reach the server Task before aborting.
    Process.sleep(200)
    [old] = starts(ctx.log)

    :ok = Session.abort(session)
    refute OSHelpers.os_alive?(old)

    assert [^old, _new] =
             wait_until(fn ->
               pids = starts(ctx.log)
               if length(pids) == 2, do: pids
             end)

    assert group(session, "s")
  end

  test "a call whose limit passes while its server starts again is not sent", ctx do
    # Delay each server start by 0.5 s so the follow-up call expires before ready.
    %{"command" => perl, "args" => args} = stub(ctx)
    slow_args = ["-c", ~S(sleep 0.5; exec "$@"), "sh", perl | args]
    entry = %{"command" => "/bin/sh", "args" => slow_args}
    script = [search("s__hang"), search("s__echo"), call("s__hang"), call("s__echo", %{"x" => 1})]

    session = start_ready(ctx, %{"s" => entry}, script, 300)
    :ok = Session.prompt(session, "go")

    assert [_s1, _s2, hang, echo] = results(4)
    assert hang == {true, "timed out after 0 s; the call may have run"}

    assert echo ==
             {true, "timed out after 0 s: the MCP server did not start, the call did not run"}
  end

  @tag timeout: 120_000
  test "the fourth call with no response fails the server", ctx do
    # Leave room for each restart inside the next call's limit.
    script = [search("s__hang") | for(_ <- 1..4, do: call("s__hang"))]
    session = start_ready(ctx, %{"s" => stub(ctx)}, script, 1_500)
    :ok = Session.prompt(session, "go")

    assert [_search | hangs] = results(5)
    assert Enum.all?(hangs, &(&1 == {true, "timed out after 1 s; the call may have run"}))

    assert %{state: {:error, "did not answer a call 4 times"}} =
             group(session, "s", &match?({:error, _}, &1))

    assert length(starts(ctx.log)) == 4
  end
end
