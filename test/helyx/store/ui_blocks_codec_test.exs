defmodule Helyx.Store.UIBlocksCodecTest do
  # Stored UI blocks on read (docs/features/ui-blocks.md).
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Helyx.{Message, Store}
  alias Helyx.Test.SessionFile

  @moduletag :tmp_dir

  setup %{tmp_dir: dir}, do: %{store: start_supervised!({Store, dir: dir})}

  defp block(i), do: %{"kind" => "progress", "text" => "b#{i}"}
  defp log_count(log, needle), do: length(String.split(log, needle)) - 1

  defp entry(id, role, ui_blocks) do
    extra =
      case role do
        "user" -> %{"origin" => %{"kind" => "user", "id" => nil}}
        "tool_result" -> %{"tool_call_id" => "c1", "tool_name" => "bash", "is_error" => false}
        _ -> %{}
      end

    %{"id" => id, "type" => "message", "role" => role, "ui_blocks" => ui_blocks}
    |> Map.put("content", [%{"type" => "text", "text" => "t"}])
    |> Map.merge(extra)
  end

  test "the blocks that a session writes read back", %{store: store} do
    call = %Message.ToolCall{id: "c1", name: "bash", arguments: %{}}
    blocks = [block(1), Map.put(block(2), "n", 10 ** 100 - 1)]
    message = %{Message.tool_result(call, {:ok, "done"}) | ui_blocks: blocks}
    plain = Message.tool_result(call, {:ok, "plain"})

    {:ok, handle} = Store.create_session(store, "sess00000001", "/repo", "test/ok")
    handle |> SessionFile.append_message(message) |> SessionFile.append_message(plain)

    assert {:ok, %{messages: [read, read_plain]}} = SessionFile.resume(store, "/repo")
    assert {read.ui_blocks, read_plain.ui_blocks} == {blocks, []}
    refute Enum.any?(SessionFile.entries(store, "sess00000001"), &(&1["ui_blocks"] == []))
  end

  test "caps at 8, drops invalid/wrong-role/101-digit blocks, cuts oversized", %{store: store} do
    eight = Enum.map(1..8, &block/1)
    max = Map.put(block(1), "n", [%{"deep" => 10 ** 100 - 1}])
    big = Map.put(block(2), "n", [%{"deep" => 10 ** 100}])
    bad = [%{"kind" => "A", "text" => ""}, %{"text" => "no kind"}, "text", 1, big]
    huge = %{"kind" => "table", "text" => String.duplicate("x", 70_000)}

    {:ok, _} = Store.create_session(store, "sess00000001", "/repo", "test/ok")

    for e <- [
          entry("toolresult01", "tool_result", eight),
          entry("toolresult02", "tool_result", Enum.map(1..9, &block/1)),
          entry("toolresult03", "tool_result", [max | bad] ++ [huge]),
          entry("toolresult04", "tool_result", block(1)),
          entry("usermessage1", "user", [block(1)]),
          entry("assistant001", "assistant", [block(1)]),
          entry("toolresult05", "tool_result", [])
        ] do
      :ok = Store.append_entry(store, "sess00000001", "message", e)
    end

    {{:ok, %{messages: messages}}, log} = with_log(fn -> SessionFile.resume(store, "/repo") end)
    assert Enum.all?(messages, &(Message.text(&1) == "t"))
    [m8, m9, filtered | dropped] = messages

    assert m8.ui_blocks == eight, "8 blocks kept"
    assert m9.ui_blocks == eight, "9th block dropped"
    assert log =~ "dropped 1 UI blocks past the count"
    assert log_count(log, "past the count") == 1

    assert [^max, %{"kind" => "table", "cut" => true} = cut] = filtered.ui_blocks
    assert map_size(cut) == 3 and byte_size(JSON.encode!(cut)) <= Helyx.UIBlock.max_bytes()
    assert log_count(log, "fails the check") == 5
    assert log_count(log, "not a list of a tool result") == 3

    assert Enum.map(dropped, &{&1.role, &1.ui_blocks}) == [
             {:tool_result, []},
             {:user, []},
             {:assistant, []},
             {:tool_result, []}
           ]
  end
end
