defmodule Helyx.Hook.CommandSettleTest do
  # `Helyx.Hook.Command` at `before_settle` in fake hands (docs/features/command-hook.md).
  use ExUnit.Case, async: true

  alias Helyx.Hook.Command
  alias Helyx.Hook.Command.{Error, Run}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Helyx.Test.Hands.fake(self())
    %{input: %{session_id: "s1", turn_id: "t1", stop_reason: :end_turn, cwd: dir}}
  end

  defp settle(input, command),
    do: Command.run(:before_settle, input, before_settle: [command: command])

  defp settle_json(input, stdout), do: settle(input, "printf '%s' '#{stdout}'")
  defp failure(fun), do: assert_raise(Error, fun).message

  test "validates config, passes Stop JSON, and maps exit codes", %{input: input, tmp_dir: dir} do
    # Verify unconfigured points settle without holding any process.
    assert Command.run(:before_settle, input, nil) == :settle
    assert Command.run(:before_settle, input, before_tool: [command: "exit 2"]) == :settle
    refute_received {:held, _}

    for {env, path} <- [
          {[before_settle: nil], [:command_hook, :before_settle]},
          {[before_settle: [command: "x", tools: ["bash"]]], [:command_hook, :before_settle]},
          {[before_settle: [command: "x", limit_ms: 0]],
           [:command_hook, :before_settle, :limit_ms]},
          {[before_settle: []], [:command_hook, :before_settle, :command]}
        ] do
      why = "its config :command_hook is invalid: #{inspect(path)}"
      assert failure(fn -> Command.run(:before_settle, input, env) end) == why, inspect(env)
    end

    assert settle(input, "cat > in.json") == :settle
    {:ok, json} = dir |> Path.join("in.json") |> File.read!() |> JSON.decode()

    assert json == %{
             "hook_event_name" => "Stop",
             "session_id" => "s1",
             "turn_id" => "t1",
             "cwd" => dir,
             "stop_reason" => "end_turn"
           }

    # Drain prior {:held, _} messages so assertions below prove the pwd run held both handles.
    drain_held()
    assert settle(input, "pwd >&2; exit 2") == {:continue, dir <> "\n"}
    assert_received {:held, {:watchdog, _, _}}
    assert_received {:held, {:command, _, _}}

    for {cmd, expected} <- [
          {"exit 0", :settle},
          {"echo checked; echo noise >&2", :settle},
          {"echo out; echo the tests fail >&2; exit 2", {:continue, "the tests fail\n"}},
          {"exit 2", {:continue, "the command exited with status 2"}},
          {~S|printf 'a\377b' >&2; exit 2|, {:continue, "a\uFFFDb"}}
        ] do
      assert settle(input, cmd) == expected, cmd
    end

    assert failure(fn -> settle(input, "echo boom >&2; exit 1") end) ==
             "the command exited with status 1: boom"
  end

  test "decodes Stop JSON, strips BOM, and rejects bad payloads", %{input: input, tmp_dir: dir} do
    no_text = {:continue, "the command asked for one more turn"}
    hso_noop = ~S|{"hookSpecificOutput":{"permissionDecision":"deny"},"suppressOutput":true}|

    for {stdout, expected} <- [
          {~S|{"decision":"block","reason":"the tests fail"}|, {:continue, "the tests fail"}},
          {~S|{"decision":"block"}|, no_text},
          {~S|{"decision":"block","reason":""}|, no_text},
          {~S|{"continue":false,"decision":"block","reason":"r"}|, :settle},
          {~S|{"continue":false,"stopReason":"done"}|, :settle},
          {~S|{"continue":true}|, :settle},
          {~S|{"reason":"r"}|, :settle},
          {hso_noop, :settle}
        ] do
      assert settle_json(input, stdout) == expected, stdout
    end

    json = ~S|{"decision":"block","reason":"x"}|
    File.write!(Path.join(dir, "out"), "\uFEFF" <> json)
    assert settle(input, "cat out") == {:continue, "x"}

    for {stdout, why} <- [
          {~S|{"decision":"approve"}|, "decision has another value"},
          {~S|{"decision":"block","reason":7}|, "reason is not a string"},
          {~S|{"continue":"no"}|, "continue is not a boolean"},
          {~S|{"hookSpecificOutput":[]}|, "hookSpecificOutput is not an object"}
        ] do
      expected = "its standard output is not an answer: " <> why
      assert failure(fn -> settle_json(input, stdout) end) == expected, stdout
    end

    dup = ~S|{"decision":"block","reason":"x","decision":"approve"}|
    dup_msg = "its standard output repeats a key in an object"
    assert failure(fn -> settle_json(input, dup) end) == dup_msg

    max = Run.max_output_bytes()
    over = "its standard output was over #{max} bytes"
    File.write!(Path.join(dir, "out"), String.duplicate(" ", max - 2) <> "\uFEFF" <> json)
    assert failure(fn -> settle(input, "cat out") end) == over
  end

  defp drain_held do
    receive do
      {:held, _} -> drain_held()
    after
      0 -> :ok
    end
  end
end
