defmodule Helyx.Provider.Codex.ToolItemsTest do
  # Tool items: open items of other types, parallel items, their order, and cut results.
  use ExUnit.Case, async: true

  import Helyx.Test.CodexFake

  alias Helyx.Message

  @moduletag :tmp_dir
  setup {Helyx.Test.CodexFake, :setup_fake}

  # Codex can run tool items side by side; the session closes the message
  # of both calls at the first result.
  test "parallel tool items return their results and oversized output arrives truncated",
       %{bin: bin, work: work} do
    big = String.duplicate("x\n", 3_000)

    fresh(bin, 1, tid(), [
      started(tid(), command("a", %{status: "inProgress"})),
      started(tid(), command("b", %{status: "inProgress"})),
      completed(tid(), command("a", done())),
      completed(tid(), command("b", %{done() | aggregatedOutput: big})),
      turn_end(tid(), "completed")
    ])

    assert [
             {:resume_id, stored_tid(), 0},
             {:tool_call, %{id: "a"}},
             {:tool_call, %{id: "b"}},
             {:tool_result, "a", {:ok, "out"}},
             {:tool_result, "b", {:ok, text}},
             {:done, _}
           ] = run_direct([Message.user("go")], work)

    assert text == Helyx.Text.truncate(big, :tail)
    assert text =~ "[truncated: showing lines 1001-3000 of 3000]"
  end

  test "a process exit during a turn or an open tool item at turn end stops the provider",
       %{bin: bin, work: work} do
    fresh(bin, 1, tid(), [started(tid(), command("a", %{status: "inProgress"}))], "exit 3\n")
    assert {:stop, {:codex_exit, 3}} = List.last(run_direct([Message.user("go")], work))

    wait = %{
      type: "collabAgentToolCall",
      id: "call_wait",
      tool: "wait",
      status: "inProgress",
      senderThreadId: tid(),
      receiverThreadIds: [],
      agentsStates: %{}
    }

    fresh(bin, 2, tid(), [started(tid(), wait), turn_end(tid(), "completed")])

    assert [
             {:resume_id, stored_tid(), 0},
             {:tool_call, %{id: "call_wait"}},
             {:stop, :tool_running}
           ] = run_direct([Message.user("go")], work)
  end

  test "Codex helyx mcpToolCall joins single open call and marks unjoined echoes :unjoined" do
    alias Helyx.Provider.Codex.Items

    item1 = %{"type" => "mcpToolCall", "id" => "m1", "server" => "helyx", "tool" => "probe"}
    item2 = %{"type" => "mcpToolCall", "id" => "m2", "server" => "helyx", "tool" => "probe"}

    # Single open helyx MCP item: claimed -> normal tool_result (joined).
    {[{:tool_call, %{id: "m1"}}], items} =
      Items.notification("item/started", %{"item" => item1}, %Items{})

    assert {"m1", items} = Items.claim_helyx_mcp(items, "probe")

    assert {[{:tool_result, "m1", {:ok, _}}], items} =
             Items.notification(
               "item/completed",
               %{"item" => Map.put(item1, "status", "completed")},
               items
             )

    # Ambiguous parallel helyx MCP items (or unjoined item): not claimed -> :unjoined tool_result.
    {_evs, items} = Items.notification("item/started", %{"item" => item1}, items)
    {_evs, items} = Items.notification("item/started", %{"item" => item2}, items)
    assert {nil, items} = Items.claim_helyx_mcp(items, "probe")

    assert {[{:tool_result, "m1", :unjoined, {:ok, _}}], items} =
             Items.notification(
               "item/completed",
               %{"item" => Map.put(item1, "status", "completed")},
               items
             )

    assert {[{:tool_result, "m2", :unjoined, {:ok, _}}], _items} =
             Items.notification(
               "item/completed",
               %{"item" => Map.put(item2, "status", "completed")},
               items
             )
  end
end
