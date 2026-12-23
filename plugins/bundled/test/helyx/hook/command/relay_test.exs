defmodule Helyx.Hook.Command.RelayTest do
  # Command hook edge cases: late child writes after exit, group signals, unreadable output.
  use ExUnit.Case, async: true

  alias Helyx.Hook.Command
  alias Helyx.Hook.Command.{Answer, Error}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    Helyx.Test.Hands.fake(self())

    %{
      input: %{
        tool: "bash",
        arguments: %{"command" => "ls é"},
        cwd: dir,
        session_id: "s1",
        turn_id: "t1",
        call_id: "c1",
        provider: nil
      }
    }
  end

  defp before(input, command),
    do: Command.run(:before_tool, input, before_tool: [command: command])

  test "ignores late child writes after exit and fails on unreadable output", %{input: input} do
    late = ~S|(sleep 0.3; printf '{"decision":"block","reason":"late"}') &|
    assert before(input, "#{late} exit 0") == :allow
    assert before(input, "#{late} echo early >&2; exit 2") == {:deny, "early\n"}

    assert assert_raise(Error, fn -> Answer.of(:unreadable, :before_tool, input) end).message ==
             "the output of the command could not be read"
  end

  test "delivers HUP and TERM group signals to the command", %{input: input} do
    for {sig, label} <- [{"HUP", "hup"}, {"TERM", "term"}] do
      cmd = "trap 'echo #{label} >&2; exit 2' #{sig}; kill -#{sig} 0; sleep 5"
      assert before(input, cmd) == {:deny, label <> "\n"}, sig
    end
  end
end
