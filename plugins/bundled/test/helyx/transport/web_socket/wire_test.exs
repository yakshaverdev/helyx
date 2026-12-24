defmodule Helyx.Transport.WebSocket.WireTest do
  # Wire encoding of UI blocks and snapshots (docs/features/wire-protocol.md).
  use ExUnit.Case, async: true

  alias Helyx.{Event, Message, UIBlock}
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.Transport.WebSocket.{Frame, Wire}

  @call %Message.ToolCall{id: "c1", name: "bash", arguments: %{}}
  # String keys, nested values, every JSON type, and text requiring JSON escaping.
  @block %{
    "kind" => "future_kind",
    "text" => "a \"plan\"\né",
    "cut" => false,
    "rows" => [%{"a" => 1, "b" => [2.5, true, false, nil, "s"]}, %{}],
    "count" => -7
  }
  @snapshot_schema ~w(instance_id seq messages older turn model queue persisting
                      usage context asks ui_blocks activated)
  @snapshot %Snapshot{
    instance_id: "i1",
    seq: 3,
    messages: [],
    turn: nil,
    model: "fake/echo",
    queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
    persisting: true,
    usage: %Totals{},
    context: nil
  }

  defp event(type, data),
    do: %Event{type: type, session_id: "s1", instance_id: "i1", turn_id: "t1", seq: 3, data: data}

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

  test "encodes ui_blocks on tool results/events and preserves the 101-digit Core boundary" do
    result = %{Message.tool_result(@call, {:ok, "ok"}) | id: "r1"}
    blocks = [@block, %{"kind" => "x", "text" => ""}]

    assert {:ok, @block} = UIBlock.check(@block)
    with_blocks = Wire.value(%{result | ui_blocks: blocks})
    assert with_blocks["ui_blocks"] == blocks
    assert wire(with_blocks)["ui_blocks"] == blocks
    assert with_blocks["is_error"] == false
    refute Map.has_key?(Wire.value(result), "ui_blocks")
    refute Map.has_key?(Wire.value(Message.user("hi", %{kind: :user, id: nil})), "ui_blocks")

    for call_id <- ["c1", nil] do
      expected = %{"call_id" => call_id, "key" => "plan", "block" => @block}
      encoded = Wire.event(event(:ui_block, %{call_id: call_id, key: "plan", block: @block}))
      assert encoded["type"] == "ui_block"
      assert encoded["data"] == expected
      assert wire(encoded)["data"] == expected
    end

    # Core refuses 101-digit integers (ADR 0011 §2); Wire writes values verbatim.
    big = Integer.pow(10, 100)
    block = %{"kind" => "progress", "text" => "t", "n" => big}
    assert UIBlock.check(block) == :error
    assert {:ok, _block} = UIBlock.check(%{block | "n" => big - 1})
    encoded = JSON.encode!(Wire.event(event(:ui_block, %{call_id: nil, key: "k", block: block})))
    assert encoded =~ ~s("n":#{big})
  end

  test "encodes snapshots with exact schema keys and ordered ui_blocks" do
    empty = Wire.snapshot(@snapshot)
    assert MapSet.new(Map.keys(empty)) == MapSet.new(@snapshot_schema)
    assert wire(empty)["ui_blocks"] == []

    p = %{"kind" => "progress", "text" => "1 of 3"}
    shown = [%{call_id: "c1", key: "p", block: @block}, %{call_id: nil, key: "plan", block: p}]

    assert wire(Wire.snapshot(%{@snapshot | ui_blocks: shown}))["ui_blocks"] == [
             %{"call_id" => "c1", "key" => "p", "block" => @block},
             %{"call_id" => nil, "key" => "plan", "block" => p}
           ]
  end
end
