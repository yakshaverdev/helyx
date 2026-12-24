defmodule Helyx.TUI.WireDecodeTest do
  # TUI rendering and error-text invariants for decoded wire values past Core bounds.
  use ExUnit.Case, async: true

  alias ExRatatui.Layout.Rect
  alias Helyx.Client.Wire.Decode
  alias Helyx.{Event, Message}
  alias Helyx.Message.{Text, ToolCall}
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.Transport.WebSocket.{Frame, Wire}
  alias Helyx.TUI.{CallLine, Footer, Link, Transcript, ViewModel}
  alias Helyx.TUI.Transcript.Item
  alias Helyx.TUI.ViewModel.Cut

  import Helyx.Test.TUIRender, only: [view_model: 1]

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
  @asst %Message{
    role: :assistant,
    id: "a1",
    content: [],
    model: "fake/echo",
    stop_reason: :tool_use,
    usage: @usage
  }
  @ev %Event{type: :ask, session_id: "s", instance_id: "i", turn_id: "t", seq: 7, data: %{}}
  @snap %Snapshot{
    instance_id: "i1",
    seq: 0,
    messages: [],
    turn: nil,
    model: "fake/echo",
    queue: %{steers: 1, follow_ups: 2, running: 3, held: 4, waiting: 5},
    persisting: true,
    usage: %Totals{},
    context: nil
  }

  defp ev(type, data, seq \\ 7, turn_id \\ "t1"),
    do: %{@ev | type: type, data: data, seq: seq, turn_id: turn_id}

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

  defp decode_event(type, data, turn_id \\ "t1"),
    do: Decode.event(wire(Wire.event(ev(type, data, 7, turn_id))))

  defp apply_all(vm, events), do: Enum.reduce(events, vm, &ViewModel.apply(&2, &1))

  defp footer_row2(vm) do
    %{text: [_row1, %{spans: spans}]} = Footer.widget("~", vm, nil, nil, nil)
    Enum.map_join(spans, & &1.content)
  end

  test "wire and hub error codes have short TUI link texts" do
    assert Link.wire_error?(:too_large)
    assert Link.error_text(:too_large) == "over the request bound"

    for code <-
          ~w(forbidden too_many_records too_many_projects unknown_project unknown_token
             too_many_schedules unknown_schedule)a do
      assert Link.wire_error?(code) and byte_size(Link.error_text(code)) <= 27
    end
  end

  test "a tool call with large integers formats within the call line bound" do
    for {args, n} <- [
          {%{"n" => 10 ** 100 - 1}, 10 ** 100 - 1},
          {%{"n" => [10 ** 100]}, 10 ** 100},
          {%{"n" => 10 ** 1_023}, 10 ** 1_023}
        ] do
      assert {:ok, %Event{data: %{tool_call: call}}} =
               decode_event(:message_update, %{tool_call: %{@call | arguments: args}})

      line = CallLine.line(call)
      assert line =~ binary_part(Integer.to_string(n), 0, 90) and byte_size(line) <= 8_192
    end
  end

  test "decoded frames past Core bounds draw within the bounds of the TUI" do
    call = %{@call | id: "c9"}
    texts = List.duplicate(%Text{text: "t"}, 1_026)
    kept_1024 = Enum.take(texts, 1_024)
    many = %{@asst | content: texts ++ [call]}
    assert {:ok, %Event{} = ended} = decode_event(:message_end, %{message: many})
    closed = %{Message.tool_result(call, {:ok, "done"}) | id: "r9"}
    vm = apply_all(view_model([]), [ended, ev(:tool_execution_end, %{message: closed}, 8)])

    assert [%Message{content: kept} = cell, {:tool, ^call, _line, ^closed}] = ViewModel.cells(vm)
    assert kept == kept_1024 ++ [%Cut{more: 2}]
    rows = Item.rows(cell, 40)
    assert {_line, {0, "[+2 more blocks]"}} = Enum.at(rows, -2)
    assert length(rows) == 1_026 and Item.search_text(cell) =~ ~r/t\n\[\+2 more blocks\]\z/

    calls = for n <- 1..3, do: %{@call | id: "x#{n}"}
    with_calls = %{ended | seq: 9, data: %{message: %{many | content: texts ++ calls}}}
    only_calls_msg = %{@asst | id: "a5", content: kept_1024 ++ calls}
    only_calls = %{ended | seq: 10, data: %{message: only_calls_msg}}
    u_blocks = List.duplicate(%Text{text: "u"}, 1_025)
    user = %{Message.user("hi", %{kind: :user, id: nil}) | content: u_blocks}
    base_res = Message.tool_result(@call, {:error, "no"})
    orphan = %{base_res | id: "r8", tool_call_id: "none", content: u_blocks}

    vm =
      apply_all(vm, [
        with_calls,
        only_calls,
        ev(:message_end, %{message: user}, 11),
        ev(:tool_execution_end, %{message: orphan}, 12)
      ])

    cells = ViewModel.cells(vm)
    assert [_, _, %Message{content: ^kept} | _] = cells
    assert %Message{content: ^kept_1024} = Enum.at(cells, -6)
    [user_cell, {:tool, nil, _line, orphan_cell}] = Enum.take(cells, -2)
    assert Item.search_text(user_cell) == String.duplicate("u", 1_024) <> "\n[+1 more blocks]"
    assert Item.search_text({:tool, nil, "l", orphan_cell}) =~ ~r/u\n\[\+1 more blocks\]\z/

    deltas =
      [:text_delta, :thinking_delta]
      |> Stream.cycle()
      |> Enum.take(1_030)
      |> Enum.with_index(13)
      |> Enum.map(fn {kind, seq} -> ev(:message_update, %{kind => "d"}, seq) end)

    screen = vm |> apply_all(deltas) |> Transcript.screen(nil, %Rect{width: 40, height: 3})
    assert Enum.any?(screen, &match?({_, _, {_, "[+6 more blocks]"}}, &1))

    model = "a model\e[2J" <> String.duplicate("m", 500)
    assert {:ok, changed} = decode_event(:model_change, %{model: model}, nil)
    vm = ViewModel.apply(view_model([]), changed)
    assert vm.model == model
    assert [{:infos, ["model: " <> shown]}] = ViewModel.cells(vm)
    assert shown == Footer.model(model) and byte_size(shown) == 256
    assert shown =~ ~r/\Aa model\?\[2Jm+\z/ and footer_row2(vm) =~ shown
  end

  test "compaction and footer render counts and capped costs past the float range" do
    big = 10 ** 1_023

    assert {:ok, %Event{} = compacted} =
             decode_event(:compaction, %{trigger: :auto, tokens_before: big, tokens_after: big})

    vm = ViewModel.apply(view_model([]), compacted)
    assert [{:infos, [line]}] = ViewModel.cells(vm)
    assert line =~ "compacted: #{div(big, 1000)}k → "

    huge = %{
      @snap
      | usage: %Totals{input: big, output: big, cache_read: big, cache_write: 0, cost: nil},
        context: %{tokens: big, window: 1, model: "fake/echo", bytes: big}
    }

    assert {:ok, {:ok, decoded, "1"}} =
             Decode.result("subscribe", %{
               "ok" => true,
               "result" => %{"sub" => "1", "snapshot" => wire(Wire.snapshot(huge))}
             })

    assert footer_row2(ViewModel.from_snapshot(decoded)) =~
             ~r/in >999B out >999B.*cache 50%.*>999%/

    vm = ViewModel.from_snapshot(%{@snap | usage: %Totals{cost: 1.0e300}})
    billed = %{@asst | usage: %{@usage | cost: 1.0e12, cost_kind: :billed}}
    later = ev(:message_end, %{message: billed})

    for current <- [vm, ViewModel.apply(vm, later)] do
      assert footer_row2(current) =~ ">$99999"
    end
  end
end
