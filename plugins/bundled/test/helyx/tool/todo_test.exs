defmodule Helyx.Tool.TodoTest do
  # The todo tool: checklist text and UI block, argument bounds, and UI block
  # size at the largest list (docs/features/todo-tool.md).
  use ExUnit.Case, async: true

  alias Helyx.Tool.Todo

  defp item(text, status \\ "pending"), do: %{"text" => text, "status" => status}
  defp run(items), do: Todo.run(%{"items" => items}, ".")

  test "formats statuses, counts, and UI blocks across valid size bounds" do
    items = [
      item("Read the brief", "done"),
      item("Write the tool", "in_progress"),
      item("Run the tests")
    ]

    assert {:ok, text, [block]} = run(items)
    assert text == "[x] Read the brief\n[>] Write the tool\n[ ] Run the tests\n1/3 done"
    assert block == %{"kind" => "todo", "text" => "1/3 done", "items" => items}

    one = [item("One")]
    assert {:ok, "[ ] One\n0/1 done", [%{"items" => ^one}]} = run(one)

    # Two bytes per character, so half the bound fits a whole UTF-8 string.
    most_text = String.duplicate("é", div(Todo.max_item_bytes(), 2))
    assert byte_size(most_text) == Todo.max_item_bytes()
    assert {:ok, _text, [_block]} = run([item(most_text)])

    # Largest valid list stays under the UIBlock byte budget unchanged.
    max = Todo.max_items()
    t = String.duplicate("a", Todo.max_item_bytes())
    full = for n <- 1..max, do: item(t, if(n == 25, do: "in_progress", else: "done"))

    assert {:ok, full_text, [big_block]} = run(full)
    assert Helyx.UIBlock.check(big_block) == {:ok, big_block}
    assert byte_size(JSON.encode!(big_block)) < Helyx.UIBlock.max_bytes()
    assert full_text =~ "#{max - 1}/#{max} done"
  end

  test "rejects invalid list sizes, texts, statuses, extra keys, and multiple in_progress" do
    max = Todo.max_items()
    bytes = Todo.max_item_bytes()
    most_text = String.duplicate("é", div(bytes, 2))
    count_err = "items must be a list of 1 to #{max} items"
    text_err = "items[0].text must be a string of 1 to #{bytes} bytes"

    for {items, expected} <- [
          {[], count_err},
          {List.duplicate(item("Step"), max + 1), count_err},
          {[item(most_text <> "a")], text_err},
          {[item("")], text_err},
          {[item("one\ntwo")], "items[0].text must hold no new line"},
          {[item("one\r\ntwo")], "items[0].text must hold no new line"},
          {[item("One", "in_progress"), item("Two", "in_progress")],
           "items: at most one item is in_progress"},
          {[item("One", "finished")],
           "items[0].status must be one of pending, in_progress, done"},
          {[Map.put(item("One"), "note", "later")],
           "items[0]: an item holds only text and status"}
        ] do
      assert {:error, msg} = run(items)
      assert msg =~ expected
    end
  end
end
