defmodule Helyx.TUI.WireDecodeTest do
  # TUI rendering and error-text invariants for decoded wire values past
  # the bounds of Core.
  use ExUnit.Case, async: true

  alias Helyx.Client.Wire.Decode
  alias Helyx.{Event, Message}
  alias Helyx.Message.{Text, Thinking, ToolCall}
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.Transport.WebSocket.Wire
  alias Helyx.TUI.{CallLine, Footer, Link, ViewModel}
  alias Helyx.TUI.Transcript.Item
  alias Helyx.TUI.ViewModel.Cut

  require Link

  @call %ToolCall{id: "c1", name: "bash", arguments: %{"command" => "ls", "n" => [1, 2.5]}}
  @usage %Helyx.Usage{
    input: 1,
    output: 2,
    cache_read: 3,
    cache_write: 4,
    cost: 0.5,
    cost_kind: :list,
    context_tokens: 10,
    context_window: 100
  }
  @queue %{steers: 1, follow_ups: 2, running: 3, held: 4, waiting: 5}

  defp user(text), do: Message.user(text, %{kind: :user, id: nil})

  defp assistant do
    %Message{
      role: :assistant,
      id: "a1",
      content: [%Text{text: "é"}, %Thinking{thinking: "t"}, @call],
      model: "fake/echo",
      stop_reason: :tool_use,
      usage: @usage
    }
  end

  defp result, do: %{Message.tool_result(@call, {:error, "no"}) | id: "r1"}

  defp event(type, data, turn_id \\ "t1"),
    do: %Event{
      type: type,
      session_id: "s1",
      instance_id: "i1",
      turn_id: turn_id,
      seq: 7,
      data: data
    }

  defp wire(value), do: value |> JSON.encode!() |> JSON.decode!()

  defp subscribe(snapshot) do
    Decode.result("subscribe", %{
      "ok" => true,
      "result" => %{"sub" => "1", "snapshot" => wire(Wire.snapshot(snapshot))}
    })
  end

  defp message_end(message, fields) do
    end_ = wire(Wire.event(event(:message_end, %{message: message})))
    update_in(end_, ["data", "message"], &Map.merge(&1, fields))
  end

  defp snapshot_of(messages) do
    %Snapshot{
      instance_id: "i1",
      seq: 0,
      messages: messages,
      turn: nil,
      model: "fake/echo",
      queue: @queue,
      persisting: true,
      usage: %Totals{},
      context: nil
    }
  end

  test "wire and hub error codes have short TUI link texts" do
    assert Link.wire_error?(:too_large) and
             Link.error_text(:too_large) == "over the request bound"

    for code <-
          ~w(forbidden too_many_records too_many_projects unknown_project unknown_token
             too_many_schedules unknown_schedule)a do
      assert Link.wire_error?(code) and byte_size(Link.error_text(code)) <= 27
    end
  end

  test "a tool call with large integers formats within the call line bound" do
    update = &wire(Wire.event(event(:message_update, %{tool_call: %{@call | arguments: &1}})))

    for {args, n} <- [
          {%{"n" => 10 ** 100 - 1}, 10 ** 100 - 1},
          {%{"n" => [10 ** 100]}, 10 ** 100},
          {%{"n" => 10 ** 1_023}, 10 ** 1_023}
        ] do
      assert {:ok, %Event{data: %{tool_call: call}}} = Decode.event(update.(args))
      line = CallLine.line(call)
      assert line =~ binary_part(Integer.to_string(n), 0, 90)
      assert byte_size(line) <= 8_192
    end
  end

  test "decoded frames past Core bounds draw within the bounds of the TUI" do
    call = %{@call | id: "c9"}
    texts = List.duplicate(%Text{text: "t"}, 1_026)
    many = %{assistant() | content: texts ++ [call]}
    assert {:ok, %Event{} = ended} = Decode.event(message_end(many, %{}))
    vm = ViewModel.apply(ViewModel.from_snapshot(snapshot_of([])), ended)
    closed = %{Message.tool_result(call, {:ok, "done"}) | id: "r9"}
    vm = ViewModel.apply(vm, %{event(:tool_execution_end, %{message: closed}) | seq: 8})
    assert [%Message{content: kept} = cell, {:tool, ^call, _line, ^closed}] = ViewModel.cells(vm)
    assert kept == Enum.take(texts, 1_024) ++ [%Cut{more: 2}]
    rows = Item.rows(cell, 40)
    assert {_line, {0, "[+2 more blocks]"}} = Enum.at(rows, -2)
    assert length(rows) == 1_024 + 2
    assert Item.search_text(cell) =~ ~r/t\n\[\+2 more blocks\]\z/

    calls = for n <- 1..3, do: %{@call | id: "x#{n}"}

    vm =
      ViewModel.apply(vm, %{ended | seq: 9, data: %{message: %{many | content: texts ++ calls}}})

    assert [_, _, %Message{content: kept} | _] = ViewModel.cells(vm)
    assert kept == Enum.take(texts, 1_024) ++ [%Cut{more: 2}]
    only_calls = %{many | id: "a5", content: Enum.take(texts, 1_024) ++ calls}
    vm = ViewModel.apply(vm, %{ended | seq: 10, data: %{message: only_calls}})
    assert %Message{content: content} = Enum.at(ViewModel.cells(vm), -4)
    assert content == Enum.take(texts, 1_024)

    user = %{user("hi") | content: List.duplicate(%Text{text: "u"}, 1_025)}
    vm = ViewModel.apply(vm, %{event(:message_end, %{message: user}) | seq: 11})
    orphan = %{result() | id: "r8", tool_call_id: "none", content: user.content}
    vm = ViewModel.apply(vm, %{event(:tool_execution_end, %{message: orphan}) | seq: 12})
    [user_cell, {:tool, nil, _line, orphan_cell}] = vm |> ViewModel.cells() |> Enum.take(-2)
    assert Item.search_text(user_cell) == String.duplicate("u", 1_024) <> "\n[+1 more blocks]"
    assert Item.search_text({:tool, nil, "l", orphan_cell}) =~ ~r/u\n\[\+1 more blocks\]\z/

    deltas =
      for {kind, n} <-
            Enum.with_index(Stream.cycle([:text_delta, :thinking_delta]) |> Enum.take(1_030)),
          do: %{event(:message_update, %{kind => "d"}) | seq: 13 + n}

    vm = Enum.reduce(deltas, vm, &ViewModel.apply(&2, &1))
    screen = Helyx.TUI.Transcript.screen(vm, nil, %ExRatatui.Layout.Rect{width: 40, height: 3})

    assert Enum.any?(screen, fn {_address, _line, {_column, text}} ->
             text == "[+6 more blocks]"
           end)

    model = "a model\e[2J" <> String.duplicate("m", 500)

    assert {:ok, changed} =
             Decode.event(wire(Wire.event(event(:model_change, %{model: model}, nil))))

    vm = ViewModel.apply(ViewModel.from_snapshot(snapshot_of([])), changed)
    assert vm.model == model
    assert [{:infos, ["model: " <> shown]}] = ViewModel.cells(vm)
    assert shown == Footer.model(model)
    assert byte_size(shown) == 256 and shown =~ ~r/\Aa model\?\[2Jm+\z/
    %{text: [_row1, %{spans: spans}]} = Footer.widget("~", vm, nil, nil, nil)
    assert Enum.map_join(spans, & &1.content) =~ shown
  end

  test "compaction and footer render counts and capped costs past the float range" do
    compaction =
      &wire(
        Wire.event(event(:compaction, %{trigger: :auto, tokens_before: &1, tokens_after: &1}))
      )

    big = 10 ** 1_023
    assert {:ok, %Event{} = compacted} = Decode.event(compaction.(big))
    vm = ViewModel.apply(ViewModel.from_snapshot(snapshot_of([])), compacted)
    assert [{:infos, [line]}] = ViewModel.cells(vm)
    assert line =~ "compacted: #{div(big, 1000)}k → "

    at = %{snapshot_of([]) | usage: %Totals{cost: 1.0e300}}

    huge = %{
      at
      | usage: %Totals{input: big, output: big, cache_read: big, cache_write: 0, cost: nil},
        context: %{tokens: big, window: 1, model: "fake/echo", bytes: big}
    }

    assert {:ok, {:ok, decoded, "1"}} = subscribe(huge)

    %{text: [_row1, %{spans: spans}]} =
      Footer.widget("~", ViewModel.from_snapshot(decoded), nil, nil, nil)

    assert Enum.map_join(spans, & &1.content) =~ ~r/in >999B out >999B.*cache 50%.*>999%/

    usage = %{@usage | cost: 1.0e12, cost_kind: :billed}
    vm = ViewModel.from_snapshot(at)
    later = event(:message_end, %{message: %{assistant() | usage: usage}})

    for vm <- [vm, ViewModel.apply(vm, later)] do
      %{text: [_row1, %{spans: spans}]} = Footer.widget("~", vm, nil, nil, nil)
      assert Enum.map_join(spans, & &1.content) =~ ">$99999"
    end
  end
end
