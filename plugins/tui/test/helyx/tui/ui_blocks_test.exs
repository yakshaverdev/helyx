defmodule Helyx.TUI.UIBlocksTest do
  # UI blocks in the TUI: `:ui_block` folding, placement and result rendering,
  # fallback text for unknown asks, and form field validation bounds.
  use ExUnit.Case, async: true

  alias ExRatatui.Layout.Rect
  alias Helyx.{Event, Message}
  alias Helyx.Message.ToolCall
  alias Helyx.Session.{Snapshot, Totals}
  alias Helyx.TUI.{Question, ViewModel}

  import Helyx.Test.TUIRender, only: [texts: 1, texts: 2, view_model: 1]

  @ev %Event{
    type: :turn_start,
    session_id: "s",
    instance_id: "i",
    turn_id: "t",
    seq: 0,
    data: %{}
  }
  @asst %Message{role: :assistant, content: [], model: "m", stop_reason: :tool_use}
  @item %{
    "question" => "Which?",
    "header" => "Pick",
    "multi_select" => false,
    "options" => [%{"label" => "a", "description" => ""}, %{"label" => "b", "description" => ""}]
  }

  defp fold(vm \\ view_model([]), specs) do
    specs
    |> Enum.with_index(vm.seq + 1)
    |> Enum.reduce(vm, fn {{type, data}, seq}, acc ->
      ViewModel.apply(acc, %{@ev | type: type, seq: seq, data: data})
    end)
  end

  defp call(id), do: %ToolCall{id: id, name: "bash", arguments: %{}}
  defp calls(ids), do: {:message_end, %{message: %{@asst | content: Enum.map(ids, &call/1)}}}
  defp block(text, fields \\ %{}), do: Map.merge(%{"kind" => "progress", "text" => text}, fields)

  defp shown(call_id, key, text, fields \\ %{}),
    do: {:ui_block, %{call_id: call_id, key: key, block: block(text, fields)}}

  defp result(id, text, blocks \\ []) do
    msg = %{Message.tool_result(call(id), {:ok, text}) | ui_blocks: blocks}
    {:tool_execution_end, %{message: msg}}
  end

  defp keys(vm),
    do: for(%{call_id: id, key: key, block: b} <- vm.ui_blocks, do: {id, key, b["text"]})

  describe "ui_block fold and render" do
    test "ui_blocks replace in place, drop on call or turn end, and load from snapshot" do
      vm =
        fold([
          {:turn_start, %{}},
          calls(["c1", "c2"]),
          shown("c1", "a", "a 1"),
          shown(nil, "a", "turn a"),
          shown("c1", "b", "b 1"),
          shown("c1", "a", "a 2"),
          shown("c2", "a", "two")
        ])

      assert keys(vm) == [
               {"c1", "a", "a 2"},
               {nil, "a", "turn a"},
               {"c1", "b", "b 1"},
               {"c2", "a", "two"}
             ]

      vm = fold(vm, [result("c1", "done")])
      assert keys(vm) == [{nil, "a", "turn a"}, {"c2", "a", "two"}]
      assert fold(vm, [{:turn_end, %{outcome: :done}}]).ui_blocks == []

      data = %{call_id: nil, key: "k", block: block("from the snapshot")}

      snapshot = %Snapshot{
        instance_id: "i",
        seq: 0,
        messages: [],
        turn: %{id: "t", partial: nil, elapsed_ms: 0},
        model: "fake/m",
        queue: %{steers: 0, follow_ups: 0, running: 0, held: 0, waiting: 0},
        persisting: true,
        usage: %Totals{},
        context: nil,
        ui_blocks: [data]
      }

      vm = ViewModel.from_snapshot(snapshot)
      assert vm.ui_blocks == [data] and texts(vm) == ["  ▪ from the snapshot"]
    end

    test "live blocks place under open cells, streaming calls, or turn end" do
      vm =
        fold([
          {:turn_start, %{}},
          calls(["c1"]),
          shown(nil, "t", "turn line"),
          shown("c1", "p", "50%", %{"cut" => true})
        ])

      assert texts(vm) == ["⚙ bash", "… awaiting result", "  ▪ 50%", "    [cut]", "  ▪ turn line"]

      early = [{:turn_start, %{}}, shown("c1", "p", "early")]
      assert texts(fold(early)) == ["  ▪ early"]
      assert texts(fold(early ++ [calls(["c1"])])) == ["⚙ bash", "… awaiting result", "  ▪ early"]

      streamed =
        fold([
          {:turn_start, %{}},
          {:message_start, %{message: %Message{role: :assistant, content: []}}},
          {:message_update, %{tool_call: call("c9")}},
          shown("c9", "p", "streamed")
        ])

      assert texts(streamed) == ["⚙ bash", "… awaiting result", "  ▪ streamed"]
    end

    test "result blocks truncate, expand, mark cut, sanitize escapes, and wrap" do
      long = Enum.map_join(1..6, "\n", &"line #{&1}")
      blocks = [block("short"), %{"kind" => "table", "text" => long, "cut" => true, "rows" => []}]
      vm = fold([{:turn_start, %{}}, calls(["c1"]), result("c1", "out", blocks)])

      assert texts(vm) ==
               ["⚙ bash", "  out", "  ▪ short", "  ▪ line 1"] ++
                 for(n <- 2..4, do: "    line #{n}") ++
                 ["  … 2 more lines (ctrl+o to expand)", "    [cut]"]

      expanded = vm |> ViewModel.toggle_expanded() |> texts()
      assert "    line 6" in expanded
      refute Enum.any?(expanded, &String.contains?(&1, "more lines"))

      dirty = "a\e]0;title\a\e[31mred\u009B2J" <> String.duplicate("x", 30)
      vm = fold([{:turn_start, %{}}, calls(["c1"]), result("c1", "out", [block(dirty)])])
      rows = texts(vm, 20)
      refute Enum.any?(rows, &String.match?(&1, ~r/[\x00-\x1F\x7F\x{80}-\x{9F}]/u))
      assert Enum.join(tl(tl(rows))) =~ "a]0;title[31mred2J"
      assert Enum.all?(rows, &(String.length(&1) <= 20))
    end
  end

  describe "asks and form validation" do
    defp ask(id, tool, request), do: %{ask_id: id, call_id: "c1", tool: tool, request: request}
    defp opt(label, description \\ ""), do: %{"label" => label, "description" => description}
    defp item(fields \\ %{}), do: Map.merge(@item, fields)

    defp form_of(questions),
      do: %{"kind" => "form", "text" => "the form", "questions" => questions}

    defp picked(asks),
      do: Question.sync(%{vm: %{view_model([]) | asks: asks}, question: nil}).question

    test "picker dispatches by kind and tool; unknown kinds fall back to text" do
      valid = form_of([item()])
      assert %Question{ask_id: "x"} = picked([ask("x", "other", valid)])

      no_kind = %{"questions" => [item()]}
      assert %Question{ask_id: "x"} = picked([ask("x", "question", no_kind)])
      assert picked([ask("x", "other", no_kind)]) == nil

      unknown = ask("u", "gate", %{"kind" => "confirm", "text" => "allow rm?", "action" => "rm"})
      assert picked([unknown]) == nil
      assert %Question{ask_id: "f"} = picked([unknown, ask("f", "question", valid)])

      vm = fold([{:turn_start, %{}}, calls(["c1"]), {:ask, unknown}])
      assert texts(vm) == ["⚙ bash", "… awaiting result", "  ▪ allow rm?"]
      vm = fold(vm, [{:ask_end, %{ask_id: "u", outcome: :ended}}])
      assert texts(vm) == ["⚙ bash", "… awaiting result"]
    end

    test "out-of-bounds forms fail closed with or without kind" do
      valid = form_of([item()])

      broken_forms = [
        no_questions: %{"kind" => "form", "text" => "the form"},
        questions_text: form_of("x"),
        questions_empty: form_of([]),
        five_questions: form_of(List.duplicate(item(), 5)),
        no_options: form_of([item(%{"options" => []})]),
        question_1001: form_of([item(%{"question" => String.duplicate("q", 1_001)})]),
        header_13: form_of([item(%{"header" => String.duplicate("é", 13)})]),
        label_61: form_of([item(%{"options" => [opt(String.duplicate("l", 61)), opt("b")]})]),
        duplicate_labels: form_of([item(%{"options" => [opt("a"), opt("a", "other")]})]),
        multi_select_text: form_of([item(%{"multi_select" => "yes"})])
      ]

      for {name, request} <- broken_forms do
        broken = ask("f", "other", request)
        refute Question.picker?(broken), "#{name} got the picker"
        assert picked([broken]) == nil, "#{name} got the picker"
        assert %Question{ask_id: "g"} = picked([broken, ask("g", "other", valid)])
        vm = fold([{:turn_start, %{}}, calls(["c1"]), {:ask, broken}])
        assert texts(vm) == ["⚙ bash", "… awaiting result", "  ▪ the form"], "#{name}"

        no_kind = ask("f", "question", Map.drop(request, ["kind", "text"]))
        refute Question.picker?(no_kind), "#{name} got the picker"
        assert picked([no_kind]) == nil, "#{name} got the picker"
        vm = fold([{:turn_start, %{}}, calls(["c1"]), {:ask, no_kind}])
        assert texts(vm) == ["⚙ bash", "… awaiting result"], "#{name}"
      end
    end

    test "a form at every bound gets the picker and renders" do
      opts =
        for i <- 1..4, do: opt(String.pad_trailing("#{i}", 60, "l"), String.duplicate("d", 300))

      at_bound =
        item(%{
          "question" => String.duplicate("q", 1_000),
          "header" => String.duplicate("😀", 12),
          "multi_select" => true,
          "options" => opts
        })

      assert byte_size(hd(opts)["label"]) == 60
      ask = ask("x", "other", form_of(List.duplicate(at_bound, 4)))
      assert Question.picker?(ask)
      assert %Question{ask_id: "x", questions: qs} = q = picked([ask])
      assert length(qs) == 4
      assert [_ | _] = Question.widgets(q, %Rect{width: 80, height: 24})
    end
  end
end
