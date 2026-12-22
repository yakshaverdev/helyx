defmodule Helyx.TUI.CallLineTest do
  use ExUnit.Case, async: true

  alias Helyx.Message.ToolCall
  alias Helyx.TUI.CallLine

  defp call(name, args), do: %ToolCall{id: "c", name: name, arguments: args}

  test "formats agent, skill, and generic tool calls on one line" do
    id = Helyx.Sessions.child_id("parent000000", "c")

    cases = [
      {"agent", %{"description" => "review", "prompt" => "p"}, nil, "⚙ agent: review"},
      {"agent", %{"description" => "review"}, "parent000000", "⚙ agent #{id}: review"},
      {"agent", %{"description" => 1}, nil, "⚙ agent description=1"},
      {"skill", %{"name" => "deploy"}, nil, "⚙ skill: deploy"}
    ]

    for {name, args, session_id, expected} <- cases do
      assert CallLine.line(call(name, args), session_id) == expected
    end
  end

  test "caps long names, arguments, and descriptions at 8,192 bytes with newlines as ␤" do
    lines = String.duplicate("\n", 1_000_000)
    args = Map.new(1..2_000, &{"k#{&1}", String.duplicate("\u00A0", 100)})
    long_nl = String.duplicate("é\n", 10_000)
    long_x = String.duplicate("x", 10_000)
    id = Helyx.Sessions.child_id("parent000000", "c")

    cases = [
      {call(lines, %{lines => 1}), nil, "⚙ ␤␤"},
      {call("bash", args), nil, "⚙ bash k"},
      {call("agent", %{"description" => long_nl}), nil, "⚙ agent: é␤"},
      {call("agent", %{"description" => long_x}), "parent000000", "⚙ agent #{id}: x"}
    ]

    for {tool_call, session_id, prefix} <- cases do
      line = CallLine.line(tool_call, session_id)
      assert byte_size(line) in 8_190..8_192
      assert String.starts_with?(line, prefix)
      refute line =~ "\n"
    end
  end
end
