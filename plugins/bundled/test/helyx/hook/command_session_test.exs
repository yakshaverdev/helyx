defmodule Helyx.Hook.CommandSessionTest do
  # `Helyx.Hook.Command` via global `:command_hook` env in a session
  # (docs/features/command-hook.md). Not async: `:command_hook` env is global.
  use ExUnit.Case, async: false

  import Helyx.Test.Events, only: [collect_until: 1, messages: 1]
  import Helyx.Test.OSHelpers

  alias Helyx.Hook.Command
  alias Helyx.{Message, Session, Sessions}
  alias Helyx.Message.ToolCall
  alias Helyx.Provider.Fake
  alias Helyx.Test.ToolRunner

  @moduletag :tmp_dir

  @hook_prefix "the hook Helyx.Hook.Command "
  # TERM cleanup must finish within `Helyx.Watchdog.grace_ms/0` minus load margin.
  @cleanup_ms Helyx.Watchdog.grace_ms() - 300
  @trapped "trap 'sleep #{@cleanup_ms / 1000}; echo done > cleaned; exit 0' TERM; " <>
             "perl -e 'print getpgrp' > pgid; sleep 30 & wait"

  setup do
    on_exit(fn -> Application.delete_env(:helyx_plugins, :command_hook) end)
  end

  defp uid(prefix), do: :"#{prefix}_#{System.unique_integer([:positive])}"
  defp put_env(env), do: Application.put_env(:helyx_plugins, :command_hook, env)
  defp start_core(plugins), do: Helyx.Core.start_link(name: uid(:hook), plugins: plugins)
  defp subdir(dir, name), do: dir |> Path.join(name) |> tap(&File.mkdir_p!/1)
  defp group(dir), do: dir |> Path.join("pgid") |> File.read!()

  defp core do
    name = uid(:command_hook)
    start_supervised!({Helyx.Core, name: name, plugins: [Fake, Helyx.Tool.Bash, Command]})
    name
  end

  defp bash(core, dir, command) do
    call = %ToolCall{id: "c1", name: "bash", arguments: %{"command" => command}}
    result = ToolRunner.run_tool(core, call, dir)
    collect_until(:turn_end)
    # Stop finished sessions before the next case mutates global `:command_hook` env.
    for %{id: id} <- Sessions.list_live(core), do: Sessions.stop(%Session{id: id, core: core})
    result
  end

  defp settle_session(core, dir, turns) do
    model = Atom.to_string(uid(:settle))
    :ok = Fake.script(core, model, turns)
    {:ok, session} = Session.start(core, model: "fake/#{model}", cwd: dir)
    {:ok, _, _} = Session.subscribe(session)
    :ok = Session.prompt(session, "go")
    session
  end

  defp assert_abort_cleanup(session, dir, wait_turn?) do
    group = wait_for_pid(Path.join(dir, "pgid"))
    assert os_alive?("-" <> group)
    assert Session.abort(session) == :ok
    if wait_turn?, do: collect_until(:turn_end)
    assert File.read!(Path.join(dir, "cleaned")) == "done\n"
    refute os_alive?("-" <> group)
  end

  test "limit/1 resolves limit_ms with 60_000 fallback and Core validates bounds" do
    put_env(before_tool: [command: "x", limit_ms: 1_500])
    assert {Command.limit(:before_tool), Command.limit(:after_tool)} == {1_500, 60_000}
    put_env(before_settle: [command: "x", limit_ms: 2_000])
    assert {Command.limit(:before_settle), Command.limit(:before_tool)} == {2_000, 60_000}

    for env <- [nil, :bad, [before_tool: :bad], [before_tool: [command: "x"]]] do
      put_env(env)
      assert Command.limit(:before_tool) == 60_000
    end

    for ms <- [600_001, nil] do
      put_env(after_tool: [command: "x", limit_ms: ms])
      assert start_core([Fake, Command]) == {:error, {:invalid_hook_limit, Command}}
    end

    put_env(after_tool: [command: "x", limit_ms: 600_000])
    assert {:ok, pid} = start_core([Fake, Command])
    Supervisor.stop(pid)
  end

  test "enforces hook verdicts, cached limit reload, and before_settle", %{tmp_dir: dir} do
    put_env(before_tool: [command: "exit 0", limit_ms: 5_000])
    core = core()

    put_env(before_tool: [command: "echo not here >&2; exit 2"])
    denied = bash(core, dir, "touch ran")
    assert denied.is_error
    assert Message.text(denied) == @hook_prefix <> "denied the call: not here\n"
    refute File.exists?(Path.join(dir, "ran"))

    # Env updates command dynamically, while Core keeps the 5_000 ms limit cached at startup.
    for {env, expected} <- [
          {[before_tool: [command: "exit 1"]],
           @hook_prefix <> "failed: the command exited with status 1; the call was not run"},
          {[after_tool: [command: "echo checked >&2; exit 2"]],
           "hi\n\n\nThe hook Helyx.Hook.Command added: checked\n"},
          {[before_tool: [command: "sleep 0.3; exit 2", limit_ms: 100]],
           @hook_prefix <> "denied the call: the command exited with status 2"}
        ] do
      put_env(env)
      assert Message.text(bash(core, dir, "echo hi")) == expected
    end

    # Exit 2 at before_settle starts one more turn with stderr, running in the session folder.
    settle_dir = subdir(dir, "settle")
    cmd = "if [ -f once ]; then exit 0; fi; touch once; echo the tests fail >&2; exit 2"
    put_env(before_settle: [command: cmd])
    settle_session(core, settle_dir, [["Done."], ["Fixed."]])
    collect_until(:turn_end)
    second = collect_until(:turn_end)

    assert [%Message{origin: %{kind: :hook, id: "Helyx.Hook.Command"}} = user] =
             for(%Message{role: :user} = m <- messages(second), do: m)

    assert Message.text(user) == "the tests fail\n"
    assert File.exists?(Path.join(settle_dir, "once"))
  end

  test "enforces limit_ms with TERM grace and hard kill", %{tmp_dir: dir} do
    put_env(before_tool: [command: @trapped, limit_ms: 800])
    core = core()

    trapped_dir = subdir(dir, "trapped")
    assert Message.text(bash(core, trapped_dir, "echo hi")) =~ "it ran past its limit of 800 ms"
    assert File.read!(Path.join(trapped_dir, "cleaned")) == "done\n"
    refute os_alive?("-" <> group(trapped_dir))

    killed_dir = subdir(dir, "killed")
    cmd = "perl -e 'print getpgrp' > pgid; sleep 30 & sleep 30"
    put_env(before_tool: [command: cmd, limit_ms: 800])

    assert Message.text(bash(core, killed_dir, "echo hi")) ==
             @hook_prefix <> "failed: it ran past its limit of 800 ms; the call was not run"

    refute os_alive?("-" <> group(killed_dir))
  end

  test "abort grants TERM grace for before_tool and before_settle", %{tmp_dir: dir} do
    core = core()

    tool_dir = subdir(dir, "tool")
    put_env(before_tool: [command: @trapped])
    call = %ToolCall{id: "c1", name: "bash", arguments: %{"command" => "touch ran"}}
    assert_abort_cleanup(ToolRunner.start_tool(core, call, tool_dir), tool_dir, true)
    refute File.exists?(Path.join(tool_dir, "ran"))

    settle_dir = subdir(dir, "settle")
    put_env(before_settle: [command: @trapped])
    assert_abort_cleanup(settle_session(core, settle_dir, [["Done."]]), settle_dir, false)
  end
end
