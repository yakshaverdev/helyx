defmodule Helyx.Provider.ClaudeCode.LimitsTest do
  # The bounds: a tool result, the replay cap, the line cap, the error
  # text, and a shutdown behind queued output.
  use ExUnit.Case, async: true

  import Helyx.Test.ClaudeCodeFake
  import Helyx.Test.HarnessDriver
  import Helyx.Test.OSHelpers

  alias Helyx.{Message, ProviderError}
  alias Helyx.Provider.ClaudeCode

  @moduletag :tmp_dir

  setup {Helyx.Test.ClaudeCodeFake, :setup_fake}

  test "replay cap keeps newest messages within 400,000 bytes and drops orphaned tool results",
       %{bin: bin, work: work} do
    big = dup("x", 150_000)
    c1 = %Message.ToolCall{id: "c1", name: "bash", arguments: %{}}
    c2 = %Message.ToolCall{id: "c1", name: "bash", arguments: %{"x" => dup("z", 100_000)}}
    {u, tr} = {&Message.user/1, &Message.tool_result/2}
    {y, w} = {dup("y", 100_000), dup("w", 250_000)}

    m1 = [u.(big), asst(big), u.("run it"), asst(c1), tr.(c1, {:ok, big}), asst(big), u.("next")]
    m2 = [u.("go"), asst(c2), tr.(c2, {:ok, y}), asst(w), u.("next")]

    cases = [
      {"no result start", m1, 2, ["run it", :assistant, :tool_result, :assistant, "next"]},
      {"cut after tool call drops its result", m2, 3, [:assistant, "next"]}
    ]

    for {{label, messages, cut, want}, n} <- Enum.with_index(cases, 1) do
      turn(bin, n, 1, reply("ok"))
      assert [{:resume_id, _id, ^cut} | _] = events_of(run_direct(messages, work))
      assert Enum.map(stdin(bin, n), &stdin_tag/1) == want, label
    end
  end

  @tag :slow
  test "history lines of exactly 400,000 bytes all go; one byte more cuts",
       %{bin: bin, work: work} do
    # The line sizes come from the same shapes the provider encodes.
    size = &(byte_size(j(&1)) + 1)
    msg = fn role, text -> %{role: role, content: [%{type: "text", text: text}]} end
    user = dup("é", 1_000)
    user_line = size.(%{type: "user", shouldQuery: false, message: msg.("user", user)})
    asst_size = &size.(%{type: "assistant", message: msg.("assistant", &1)})
    fill = 400_000 - user_line - (asst_size.("x") - 1)

    for {{extra, cut}, n} <- Enum.with_index([{-1, 0}, {0, 0}, {1, 1}], 1) do
      turn(bin, n, 1, reply("ok"))
      text = dup("x", fill + extra)
      assert asst_size.(text) + user_line == 400_000 + extra
      messages = [Message.user(user), asst(text), Message.user("next")]
      assert [{:resume_id, _id, ^cut} | _] = events_of(run_direct(messages, work))
      assert length(stdin(bin, n)) == 3 - cut
    end
  end

  @tag :slow
  test "16 MiB streaming line cap reads at the limit and stops one byte over",
       %{bin: bin, work: work} do
    turn(bin, 1, 1, reply("ok"))
    ok_cmd = ~s(head -c 16777216 /dev/zero | tr '\\0' 'x'; echo; out out.turn.1.1\n)
    File.write!(Path.join(bin, "turn.1.1"), ok_cmd)
    assert [{:resume_id, _id, 0}, {:text_delta, "ok"}, {:done, _}] = events_of(run_hi(work))

    File.write!(Path.join(bin, "turn.2.1"), ~s(head -c 16777217 /dev/zero | tr '\\0' 'x'\n))
    assert {:stop, {:line_over_limit, 16_777_216}} = List.last(run_hi(work))
  end

  test "fast bounds: single-write 16 MiB, huge ints, tool results, and error caps",
       %{bin: bin, work: work} do
    # Program 1: a line one byte over 16 MiB with its newline in one write stops the provider.
    File.write!(Path.join(bin, "line"), [dup("x", 16_777_217), "\n"])
    File.write!(Path.join(bin, "turn.1.1"), ~s(cat "$d/line"\n))
    assert {:stop, {:line_over_limit, 16_777_216}} = List.last(run_hi(work))

    # Program 2: valid stream_event deltas with a 100-digit integer (decodes) and 101-digit integer (skipped).
    with_int = fn text, digits ->
      String.replace_suffix(delta(text), "}", ~s(,"n":#{dup("9", digits)}}))
    end

    turn(bin, 2, 1, begin() ++ [with_int.("fit", 100), with_int.("skip", 101), result("fit")])
    assert [{:resume_id, _id, 0}, {:text_delta, "fit"}, {:done, _}] = events_of(run_hi(work))

    # Program 3: a tool result over the limits arrives cut, with the notice.
    big = dup("x\n", 3_000)
    tool_lines = [tool_use("toolu_01", %{"command" => "seq"}), tool_result("toolu_01", big)]
    turn(bin, 3, 1, begin() ++ tool_lines ++ [result("Done.", 2)])
    events = events_of(run_direct([], work))
    assert [text] = for({:tool_result, "toolu_01", {:ok, t}} <- events, do: t)
    assert text == Helyx.Text.truncate(big, :tail)
    assert text =~ "[truncated: showing lines 1001-3000 of 3000]"

    # Programs 4..7: error text and subtype cut at 2,000 bytes, not in a character.
    # {text of the errors and of the subtype, bytes kept of each}
    cases = [{dup("a", 1_999), 1_999}, {dup("a", 2_000), 2_000}, {dup("a", 2_001), 2_000}]

    for {{text, want}, n} <- Enum.with_index(cases ++ [{"a" <> dup("é", 1_000), 1_999}], 4) do
      err = %{type: "result", subtype: text, is_error: true, num_turns: 1, queued_turn_count: 0}
      turn(bin, n, 1, begin() ++ [j(Map.put(err, :errors, [text]))])
      assert [_, {:error, %ProviderError{kind: subtype, text: kept}}] = events_of(run_hi(work))
      assert {byte_size(kept), byte_size(subtype)} == {want, want}
      assert String.valid?(kept) and String.valid?(subtype)
    end
  end

  # The line cap bounds each line, not the number of lines in the mailbox
  # (#167). The program writes 1,000 JSON lines of 64 KB while the harness
  # process is suspended, so they are all queued before the shutdown. Their
  # decode, 1.5 ms a line, takes longer than the 1,000 ms wait for the
  # `:DOWN` (the test fails on code that traps exits), and load only makes
  # it longer. The right code ends at once, so the 1,000 ms are the margin
  # for load.
  @load_down_ms 1_000

  test "a shutdown behind queued stdout ends the provider process at once",
       %{bin: bin, work: work, tmp_dir: tmp} do
    line = j(%{type: "other", pad: List.duplicate(1, 32_768)})
    File.write!(Path.join(bin, "lines"), List.duplicate([line, "\n"], 1_000))
    [ready, go, written] = Enum.map(~w(ready go written), &Path.join(tmp, &1))

    File.write!(
      Path.join(bin, "turn.1.1"),
      ~s(echo $$ > "#{ready}"\nwhile [ ! -e "#{go}" ]; do sleep 0.05; done\n) <>
        ~s(cat "$d/lines"\necho $$ > "#{written}"\nsleep 30\n)
    )

    test = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:helyx_session, test)
        ctx = %Helyx.Context{messages: [Message.user("hi")]}
        {_from, actions, state} = request(harness(work), {:turn, "t1", ctx})
        pump(ClaudeCode, state, actions, fn _ -> false end)
      end)

    for _hold <- 1..2 do
      assert_receive {:"$gen_call", from, {:hold, _handle}}
      GenServer.reply(from, :ok)
    end

    program = wait_for_pid(ready)
    :erlang.suspend_process(pid)
    File.write!(go, "")
    wait_for_pid(written)
    Process.exit(pid, :shutdown)
    :erlang.resume_process(pid)

    assert_receive {:DOWN, ^ref, :process, _pid, :shutdown}, @load_down_ms
    # The port closes with its owner, so the watchdog ends the group.
    assert group_gone_within?(program)
  end

  defp dup(str, n), do: String.duplicate(str, n)
  defp asst(text) when is_binary(text), do: asst(%Message.Text{text: text})
  defp asst(block), do: %Message{role: :assistant, content: [block]}
  defp run_hi(work), do: run_direct([Message.user("hi")], work)

  defp stdin_tag(%{"type" => "assistant"}), do: :assistant
  defp stdin_tag(%{"message" => %{"content" => [%{"type" => "tool_result"}]}}), do: :tool_result
  defp stdin_tag(%{"message" => %{"content" => [%{"text" => text}]}}), do: text
end
