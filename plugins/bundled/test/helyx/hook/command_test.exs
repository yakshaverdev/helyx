defmodule Helyx.Hook.CommandTest do
  # Runs `Helyx.Hook.Command` with explicit configs in fake hands (docs/features/command-hook.md).
  use ExUnit.Case, async: true

  alias Helyx.Hook.Command
  alias Helyx.Hook.Command.{Error, Run}

  @moduletag :tmp_dir

  @max Run.max_output_bytes()

  setup %{tmp_dir: dir} do
    Helyx.Test.Hands.fake(self())

    input = %{
      tool: "bash",
      arguments: %{"command" => "ls é"},
      cwd: dir,
      session_id: "s1",
      turn_id: "t1",
      call_id: "c1",
      provider: nil
    }

    %{input: input, after: Map.put(input, :result, {:ok, "out"})}
  end

  defp before(input, command, opts \\ []),
    do: Command.run(:before_tool, input, before_tool: [command: command] ++ opts)

  defp after_tool(input, cmd), do: Command.run(:after_tool, input, after_tool: [command: cmd])
  defp failure(fun), do: assert_raise(Error, fun).message
  defp bytes(size, char), do: "head -c #{size} /dev/zero | tr '\\0' #{char}"
  defp opt(point, key, vals), do: for(v <- vals, do: [{point, [{:command, "x"}, {key, v}]}])

  # JSON answer padded in front with spaces to `size` bytes.
  defp padded(size, reason) do
    json = ~s|{"decision":"block","reason":"#{reason}"}|
    "head -c #{size - byte_size(json)} /dev/zero | tr '\\0' ' '; printf '%s' '#{json}'"
  end

  defp check_bad(path, envs, points) do
    why = "its config :command_hook is invalid: #{inspect(path)}"

    for env <- envs, {point, input, default} <- points do
      check_point(path, why, point, input, default, env)
    end
  end

  defp check_point(path, why, point, input, default, env) do
    if path == [:command_hook] or Enum.at(path, 1) == point do
      assert failure(fn -> Command.run(point, input, env) end) == why, inspect({point, env})
    else
      assert Command.run(point, input, env) == default, inspect({point, env})
    end
  end

  test "no-ops, JSON input, and cwd", %{input: input, after: after_input, tmp_dir: dir} do
    # Verify no process is held when config is absent, point is missing, or tool is filtered out.
    assert Command.run(:before_tool, input, nil) == :allow
    assert Command.run(:after_tool, after_input, nil) == :keep
    assert Command.run(:before_tool, input, after_tool: [command: "exit 1"]) == :allow
    assert before(input, "touch ran; exit 2", tools: ["read"]) == :allow
    refute_received {:held, _}
    refute File.exists?(Path.join(dir, "ran"))
    assert {:deny, _} = before(input, "touch ran; exit 2", tools: ["read", "bash"])
    assert File.exists?(Path.join(dir, "ran"))

    assert before(input, "cat > in.json") == :allow
    {:ok, json} = dir |> Path.join("in.json") |> File.read!() |> JSON.decode()

    assert json == %{
             "hook_event_name" => "PreToolUse",
             "session_id" => "s1",
             "turn_id" => "t1",
             "cwd" => dir,
             "tool_name" => "bash",
             "tool_input" => %{"command" => "ls é"},
             "tool_use_id" => "c1",
             "provider" => nil
           }

    text = String.duplicate("é", 40_000) <> <<0xFF>>
    assert after_tool(%{after_input | result: {:error, text}}, "cat > in.json") == :keep
    {:ok, after_json} = dir |> Path.join("in.json") |> File.read!() |> JSON.decode()
    assert after_json["hook_event_name"] == "PostToolUse"

    assert after_json["tool_response"] == %{
             "status" => "error",
             "text" => Helyx.Message.cut_result(text)
           }

    # Drain prior {:held, _} messages so assertions below prove the pwd run held both handles.
    drain_held()

    assert before(input, ~S|printf '{"decision":"approve","reason":"%s"}' "$(pwd)"|) ==
             {:allow, dir}

    assert_received {:held, {:watchdog, _, _}}
    assert_received {:held, {:command, _, _}}
  end

  defp drain_held do
    receive do
      {:held, _} -> drain_held()
    after
      0 -> :ok
    end
  end

  test "exit codes, signals, and start errors", %{input: input, after: after_input} do
    assert after_tool(after_input, "echo '  [1]'") == :keep

    for {cmd, expected} <- [
          {"exit 0", :allow},
          {"echo checked; echo noise >&2", :allow},
          {"echo out; echo no >&2; exit 2", {:deny, "no\n"}},
          {"exit 2", {:deny, "the command exited with status 2"}},
          {"echo ' ' >&2; exit 2", {:deny, "the command exited with status 2"}},
          {~S|printf 'a\377b' >&2; exit 2|, {:deny, "a\uFFFDb"}}
        ] do
      assert before(input, cmd) == expected, cmd
    end

    assert after_tool(%{after_input | result: {:error, "out"}}, "echo fix it >&2; exit 2") ==
             {:replace, {:error, "out\n\nThe hook Helyx.Hook.Command added: fix it\n"}}

    for {cmd, expected} <- [
          {"echo boom >&2; exit 1", "the command exited with status 1: boom"},
          {"exit 3", "the command exited with status 3"},
          {"kill -9 $$", "the command exited with status 137"}
        ] do
      assert failure(fn -> before(input, cmd) end) == expected, cmd
    end

    gone = %{input | cwd: Path.join(input.cwd, "gone")}
    assert failure(fn -> before(gone, "exit 0") end) =~ "the command did not start: "
  end

  test "detached child does not hold the hook", %{input: input} do
    assert before(input, "sleep 30 & exit 2") == {:deny, "the command exited with status 2"}
    assert_received {:held, {:command, group, _record} = handle}

    try do
      # The child still runs: the hook did not wait for it.
      assert {_, 0} = System.cmd("kill", ["-0", "--", "-#{group}"], stderr_to_stdout: true)
    after
      deadline = System.monotonic_time(:millisecond) + 5_000
      assert Command.release([handle], :deliver, deadline) == []
    end
  end

  test "stdout and stderr output bounds", %{input: input} do
    over = "its standard output was over #{@max} bytes"
    assert before(input, padded(@max - 1, "r")) == {:deny, "r"}
    assert before(input, padded(@max, "r")) == {:deny, "r"}
    assert before(input, padded(@max, "é")) == {:deny, "é"}
    assert before(input, bytes(@max + 1, "a")) == :allow
    assert before(input, bytes(@max, "' '")) == :allow

    for cmd <- [padded(@max + 1, "r"), padded(@max + 1, "é"), bytes(@max + 1, "' '")] do
      assert failure(fn -> before(input, cmd) end) == over
    end

    for size <- [@max - 1, @max, @max + 1, @max + 100_000] do
      assert before(input, bytes(size, "a") <> " >&2; exit 2") ==
               {:deny, String.duplicate("a", min(size, @max))}
    end

    # `é` is two bytes: one at the bound and one over it.
    cmd = bytes(@max - 1, "a") <> " >&2; printf 'éb' >&2; exit 2"
    assert before(input, cmd) == {:deny, String.duplicate("a", @max - 1) <> "\uFFFD"}
  end

  test "config validation, point isolation, and limit_ms", %{input: input, after: after_input} do
    points = [{:before_tool, input, :allow}, {:after_tool, after_input, :keep}]
    bt_bad = ["x", nil, [{false, 1}, command: "x"], [command: "x", matcher: "bash"]]
    cmds = [[] | for(c <- ["", "a\0b", <<0xFF>>, nil], do: [command: c])]

    for {path, envs} <- [
          {[:command_hook],
           [
             :bad,
             [before_compact: [command: "x"]],
             [{nil, [command: "x"]}],
             [before_tool: [command: "x"], before_tool: [command: "y"]]
           ]},
          {[:command_hook, :before_tool], for(v <- bt_bad, do: [before_tool: v])},
          {[:command_hook, :after_tool], [[after_tool: nil]]},
          {[:command_hook, :before_tool, :command], for(v <- cmds, do: [before_tool: v])},
          {[:command_hook, :before_tool, :limit_ms],
           opt(:before_tool, :limit_ms, [0, 600_001, nil])},
          {[:command_hook, :before_tool, :tools], opt(:before_tool, :tools, ["bash", [:bash]])},
          {[:command_hook, :after_tool, :tools], opt(:after_tool, :tools, [["a" | "b"], nil])}
        ] do
      check_bad(path, envs, points)
    end

    # A bad entry fails its own point only; a valid entry at the other point still runs.
    ran = [command: "echo ran >&2; exit 2"]
    added = {:replace, {:ok, "out\n\nThe hook Helyx.Hook.Command added: ran\n"}}
    bad_bt = [{false, 1}, command: "x"]
    assert Command.run(:after_tool, after_input, before_tool: bad_bt, after_tool: ran) == added
    env_at = [after_tool: [command: "x", tools: nil], before_tool: ran]
    assert Command.run(:before_tool, input, env_at) == {:deny, "ran\n"}

    for ms <- [1, 600_000] do
      assert match?({:deny, _}, before(input, "exit 2", limit_ms: ms))
    end
  end
end
