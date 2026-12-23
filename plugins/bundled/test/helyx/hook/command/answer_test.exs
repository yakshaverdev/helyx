defmodule Helyx.Hook.Command.AnswerTest do
  # JSON answers on stdout of `Helyx.Hook.Command` in fake hands (docs/features/command-hook.md).
  use ExUnit.Case, async: true

  alias Helyx.Hook.Command
  alias Helyx.Hook.Command.{Answer, Error, Run}

  @moduletag :tmp_dir

  @max Run.max_output_bytes()
  @over "its standard output was over #{@max} bytes"
  @no_stop "continue false asks to stop the agent, which a hook cannot"
  @unsupported " asks for what a Helyx hook does not do"
  @block_json ~S|{"decision":"block","reason":"no"}|

  # Multibyte code points of JavaScript `String.prototype.trim()`.
  @js_spaces [0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF] ++
               Enum.to_list(0x2000..0x200A)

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

  defp run(point, input, command), do: Command.run(point, input, [{point, [command: command]}])
  defp run_json(point, input, stdout), do: run(point, input, "printf '%s' '#{stdout}'")
  defp failure(fun), do: assert_raise(Error, fun).message
  defp hso(fields), do: ~s|{"hookSpecificOutput":{#{fields}}}|
  defp dec_hso(dec, fields), do: ~s|{#{dec},"hookSpecificOutput":{#{fields}}}|

  # Kept head of a cut stdout: spaces plus `tail` totalling `@max` bytes.
  defp cut(tail),
    do: {:exit, 0, String.duplicate(" ", @max - byte_size(tail)) <> tail, true, ""}

  defp assert_not_answers(point, input, cases) do
    for {stdout, why} <- cases do
      expected = "its standard output is not an answer: " <> why
      assert failure(fn -> run_json(point, input, stdout) end) == expected, stdout
    end
  end

  test "before_tool decodes JSON and strips JS trim() whitespace", %{input: input} do
    deny = {:deny, "the command denied the call"}
    deny_hso = ~S|"permissionDecision":"deny"|
    dec_r = ~S|"decision":"block","reason":"r"|

    for {stdout, expected} <- [
          {hso(deny_hso <> ~S|,"permissionDecisionReason":"no"|), {:deny, "no"}},
          {hso(deny_hso), deny},
          {hso(~S|"permissionDecision":"allow","permissionDecisionReason":"ok"|), {:allow, "ok"}},
          {hso(~S|"permissionDecision":"allow","permissionDecisionReason":""|), :allow},
          {~S|{"decision":"block","reason":"old"}|, {:deny, "old"}},
          {~S|{"decision":"approve","reason":"fine"}|, {:allow, "fine"}},
          {dec_hso(~S|"decision":"approve"|, deny_hso), deny},
          {dec_hso(~S|"decision":"block"|, ~S|"permissionDecision":"allow"|), deny},
          {dec_hso(dec_r, deny_hso), {:deny, "r"}},
          {dec_hso(dec_r, deny_hso <> ~S|,"permissionDecisionReason":"p"|), {:deny, "p"}},
          {dec_hso(~S|"decision":"approve","reason":"fine"|, deny_hso), deny},
          {~S|{"continue":true,"systemMessage":"x","decision":null}|, :allow},
          {~S|  {"suppressOutput":true}|, :allow}
        ] do
      assert run_json(:before_tool, input, stdout) == expected, stdout
    end

    # BOM, form feed, vertical tab, NBSP, line separator are JS trim() spaces; NUL is not.
    for space <- ["\uFEFF", "\f", "\v", "\u00A0", "\u2028", " \n"] do
      File.write!(Path.join(input.cwd, "out"), space <> @block_json <> space)
      assert run(:before_tool, input, "cat out") == {:deny, "no"}
    end

    File.write!(Path.join(input.cwd, "out"), <<0>> <> @block_json)
    assert run(:before_tool, input, "cat out") == :allow
  end

  test "before_tool rejects invalid shapes, dup keys, and bad JSON", %{input: input} do
    assert_not_answers(:before_tool, input, [
      {hso(~S|"permissionDecision":"ask"|), "permissionDecision has another value"},
      {hso(~S|"permissionDecision":"defer"|), "permissionDecision has another value"},
      {hso(~S|"updatedInput":{"command":"ls"}|), "updatedInput" <> @unsupported},
      {~S|{"continue":false}|, @no_stop},
      {~S|{"continue":"no"}|, "continue is not a boolean"},
      {~S|{"hookSpecificOutput":[]}|, "hookSpecificOutput is not an object"},
      {~S|{"decision":"block","reason":7}|, "reason is not a string"},
      {~S|{"decision":"allow"}|, "decision has another value"},
      {hso(~S|"permissionDecision":"deny","permissionDecisionReason":[]|),
       "permissionDecisionReason is not a string"}
    ])

    dup_msg = "its standard output repeats a key in an object"

    for stdout <- [
          ~S|{"decision":"approve","decision":"block","reason":"no"}|,
          hso(~S|"permissionDecision":"deny","permissionDecision":"allow"|)
        ] do
      assert failure(fn -> run_json(:before_tool, input, stdout) end) == dup_msg, stdout
    end

    assert failure(fn -> run(:before_tool, input, ~S|echo '{"a":'|) end) ==
             "its standard output is not a JSON object"
  end

  test "after_tool decodes, sanitizes UTF-8, and rejects bad JSON", %{after: input} do
    both = dec_hso(~S|"decision":"block","reason":"r"|, ~S|"additionalContext":"c"|)
    added = "out\n\nThe hook Helyx.Hook.Command added: r\n\nThe hook Helyx.Hook.Command added: c"
    assert run_json(:after_tool, input, both) == {:replace, {:ok, added}}

    for stdout <- [
          ~S|{"reason":"r"}|,
          ~S|{"decision":"block"}|,
          hso(~S|"permissionDecision":"deny","updatedInput":{}|)
        ] do
      assert run_json(:after_tool, input, stdout) == :keep, stdout
    end

    assert run(:after_tool, %{input | result: {:ok, <<"a", 0xFF>>}}, "echo x >&2; exit 2") ==
             {:replace, {:ok, "a\uFFFD\n\nThe hook Helyx.Hook.Command added: x\n"}}

    assert_not_answers(:after_tool, input, [
      {~S|{"decision":"block","reason":7}|, "reason is not a string"},
      {hso(~S|"additionalContext":{}|), "additionalContext is not a string"},
      {~S|{"hookSpecificOutput":"x"}|, "hookSpecificOutput is not an object"},
      {~S|{"continue":false,"decision":"block","reason":"r"}|, @no_stop},
      {~S|{"continue":0}|, "continue is not a boolean"},
      {hso(~S|"updatedMCPToolOutput":"x"|), "updatedMCPToolOutput" <> @unsupported},
      {~S|{"decision":"approve"}|, "decision has another value"}
    ])
  end

  test "rejects split JS whitespace at cut", %{input: input, after: after_input} do
    settle = %{session_id: "s1", turn_id: "t1", stop_reason: :end_turn, cwd: input.cwd}
    points = [before_tool: input, after_tool: after_input, before_settle: settle]

    for space <- @js_spaces,
        char = <<space::utf8>>,
        k <- 1..(byte_size(char) - 1)//1,
        {point, pt_in} <- points do
      msg = failure(fn -> Answer.of(cut(binary_part(char, 0, k)), point, pt_in) end)
      assert msg == @over, "U+#{Integer.to_string(space, 16)}, #{k} bytes, #{point}"
    end

    for {point, pt_in} <- points do
      assert_raise Error, @over, fn -> Answer.of(cut("\u3000"), point, pt_in) end
      assert Answer.of(cut("\u3001"), point, pt_in) == Answer.default(point)
    end

    # First two bytes of U+3001 match U+3000, so the cut cannot distinguish them and fails.
    assert_raise Error, @over, fn -> Answer.of(cut(<<0xE3, 0x80>>), :before_tool, input) end

    payload = String.duplicate(" ", @max - 1) <> "\u3000" <> @block_json
    File.write!(Path.join(input.cwd, "out"), payload)
    assert failure(fn -> run(:before_tool, input, "cat out") end) == @over
  end
end
