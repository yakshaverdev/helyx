defmodule Helyx.Hook.Command.RelayTest do
  # Command hook execution edge cases: background children writing after exit,
  # group signals (HUP/TERM), and unreadable output handling.
  use ExUnit.Case, async: true

  alias Helyx.Hook.Command
  alias Helyx.Hook.Command.{Answer, Error}

  @moduletag :tmp_dir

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

  defp env(point, command), do: [{point, [command: command]}]

  defp before(input, command), do: Command.run(:before_tool, input, env(:before_tool, command))

  defp failure(fun) do
    error = assert_raise Error, fun
    error.message
  end

  describe "the answer is what the command wrote before it exited" do
    test "what a child writes after the exit is not read", %{input: input} do
      late = ~S|(sleep 0.3; printf '{"decision":"block","reason":"late"}') &|
      assert before(input, "#{late} exit 0") == :allow
      assert before(input, "#{late} echo early >&2; exit 2") == {:deny, "early\n"}
    end
  end

  describe "group signals" do
    test "a HUP to the group reaches the command", %{input: input} do
      command = "trap 'echo hup >&2; exit 2' HUP; kill -HUP 0; sleep 5"
      assert before(input, command) == {:deny, "hup\n"}
    end

    test "a TERM to the group reaches the command", %{input: input} do
      command = "trap 'echo term >&2; exit 2' TERM; kill -TERM 0; sleep 5"
      assert before(input, command) == {:deny, "term\n"}
    end
  end

  test "unreadable output fails the hook", %{input: input} do
    assert failure(fn -> Answer.of(:unreadable, :before_tool, input) end) ==
             "the output of the command could not be read"
  end
end
