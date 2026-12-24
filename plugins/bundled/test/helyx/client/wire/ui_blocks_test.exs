defmodule Helyx.Client.Wire.UIBlocksTest do
  # Wire decoding of UI blocks (`docs/features/wire-protocol.md`, `docs/features/ui-blocks.md`).
  use ExUnit.Case, async: true

  alias Helyx.Client.Wire.Decode
  alias Helyx.{Event, Message, UIBlock}
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.Transport.WebSocket.{Frame, Wire}

  @call %Message.ToolCall{id: "c1", name: "bash", arguments: %{}}
  @block %{"kind" => "progress", "text" => "1 of 3", "done" => 1, "of" => 3}
  @unknown %{
    "kind" => "future_kind",
    "text" => "a \"plan\"\né",
    "cut" => true,
    "rows" => [%{"a" => [2.5, true, false, nil, "s"]}, %{}]
  }

  defp event(type, data),
    do: %Event{type: type, session_id: "s1", instance_id: "i1", turn_id: "t1", seq: 3, data: data}

  defp result(blocks),
    do: %{Message.tool_result(@call, {:ok, "ok"}) | id: "r1", ui_blocks: blocks}

  defp calls, do: %Message{role: :assistant, id: "a1", content: [@call], stop_reason: :tool_use}

  defp snapshot(messages, ui_blocks) do
    %Snapshot{
      instance_id: "i1",
      seq: 3,
      messages: messages,
      turn: %{id: "t1", partial: nil, elapsed_ms: 0},
      model: "fake/echo",
      queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
      persisting: true,
      usage: %Totals{},
      context: nil,
      ui_blocks: ui_blocks
    }
  end

  # Exercise the real outbound frame path (`Frame.encode/1` + `Frame.decode/3` `:outbound`).
  defp wire(value) do
    {tag, %{"v" => decoded}} =
      %{"type" => "x", "v" => value}
      |> Frame.encode()
      |> Enum.reduce({:more, nil}, fn chunk, {:more, parts} ->
        Frame.decode(IO.iodata_to_binary(chunk), parts, :outbound)
      end)

    assert tag in [:frame, :joined]
    decoded
  end

  defp wire_event(ev), do: wire(Wire.event(ev))

  defp subscribe(snap_json) do
    res = %{"ok" => true, "result" => %{"sub" => "1", "snapshot" => snap_json}}
    Decode.result("subscribe", res)
  end

  defp shown(block, call_id \\ "c1"),
    do: wire_event(event(:ui_block, %{call_id: call_id, key: "p", block: block}))

  test "decodes valid ui_block events, tool result ui_blocks, and snapshots" do
    for call_id <- ["c1", nil], block <- [@block, @unknown] do
      ev = event(:ui_block, %{call_id: call_id, key: "p", block: block})
      assert Decode.event(wire_event(ev)) == {:ok, ev}
    end

    for blocks <- [[], [@block], [@unknown | List.duplicate(@block, 7)]] do
      ev = event(:tool_execution_end, %{message: result(blocks)})
      assert Decode.event(wire_event(ev)) == {:ok, ev}
    end

    empty_ev = wire_event(event(:tool_execution_end, %{message: result([])}))
    empty_wire = put_in(empty_ev, ["data", "message", "ui_blocks"], [])
    assert {:ok, %Event{data: %{message: %Message{ui_blocks: []}}}} = Decode.event(empty_wire)

    shown_blocks = [
      %{call_id: "c1", key: "p", block: @block},
      %{call_id: nil, key: "plan", block: @unknown}
    ]

    for snap <- [
          snapshot([calls()], shown_blocks),
          snapshot([calls(), result([@block])], []),
          snapshot([], [])
        ] do
      assert subscribe(wire(Wire.snapshot(snap))) == {:ok, {:ok, snap, "1"}}
    end
  end

  test "rejects malformed ui_block events, message ui_blocks, and snapshot ui_blocks" do
    good = shown(@block)
    ok_res = wire_event(event(:tool_execution_end, %{message: result([@block])}))
    start = wire_event(event(:message_start, %{message: calls()}))

    for broken <- [
          shown(%{@block | "kind" => 1}),
          shown(%{@block | "kind" => "Progress"}),
          shown(%{@block | "kind" => String.duplicate("k", 65)}),
          shown(Map.delete(@block, "text")),
          shown(%{@block | "text" => nil}),
          shown(Map.put(@block, "cut", "yes")),
          shown("1 of 3"),
          put_in(good, ["data", "key"], ""),
          put_in(good, ["data", "key"], String.duplicate("k", 65)),
          put_in(good, ["data", "call_id"], 1),
          update_in(good["data"], &Map.delete(&1, "call_id")),
          update_in(good["data"], &Map.delete(&1, "block")),
          put_in(ok_res, ["data", "message", "ui_blocks"], List.duplicate(@block, 9)),
          put_in(ok_res, ["data", "message", "ui_blocks"], @block),
          put_in(ok_res, ["data", "message", "ui_blocks"], [%{"text" => "t"}]),
          put_in(start, ["data", "message", "ui_blocks"], [@block])
        ] do
      assert Decode.event(broken) == :error, inspect(broken)
    end

    # Upper bounds that must pass: 64-byte kind/key and 8 tool-result blocks.
    for valid <- [
          shown(%{@block | "kind" => String.duplicate("k", 64)}),
          put_in(good, ["data", "key"], String.duplicate("é", 32)),
          put_in(ok_res, ["data", "message", "ui_blocks"], List.duplicate(@block, 8))
        ] do
      assert match?({:ok, %Event{}}, Decode.event(valid)), inspect(valid)
    end

    base_snap = wire(Wire.snapshot(snapshot([], [])))
    assert subscribe(Map.delete(base_snap, "ui_blocks")) == :error
    assert subscribe(%{base_snap | "ui_blocks" => [%{"key" => "p"}]}) == :error
  end

  test "enforces block byte size and integer digit bounds" do
    base = %{"kind" => "k", "text" => ""}
    room = UIBlock.max_bytes() - byte_size(JSON.encode!(base))
    # Each newline encodes as two bytes in JSON.
    text = String.duplicate("\n", div(room, 2)) <> String.duplicate("a", rem(room, 2))
    at = %{base | "text" => text}
    assert byte_size(JSON.encode!(at)) == UIBlock.max_bytes()

    assert match?({:ok, %Event{}}, Decode.event(shown(at)))
    assert Decode.event(shown(%{at | "text" => text <> "a"})) == :error

    # 100-digit ints pass; 101-digit ints pass Frame.decode but fail UIBlock check (ADR 0011 §2).
    for {digits, taken?} <- [{100, true}, {101, false}],
        n = Integer.pow(10, digits - 1),
        value <- [n, -n, [%{"n" => n}]] do
      frame = %{"type" => "event", "sub" => "1", "event" => shown(%{@block | "done" => value})}
      assert {:frame, %{"event" => decoded}} = Frame.decode(JSON.encode!(frame), nil, :outbound)

      if taken? do
        assert match?({:ok, %Event{}}, Decode.event(decoded)), "#{digits} digits"
      else
        assert Decode.event(decoded) == :error, "#{digits} digits"
      end
    end

    # Past the 1,024-digit frame bound, Frame.decode itself refuses the frame.
    over_frame = ~s({"type":"event","sub":"1","event":{"n":#{String.duplicate("9", 1_025)}}})
    assert Frame.decode(over_frame, nil, :outbound) == {:close, 4400}
  end
end
