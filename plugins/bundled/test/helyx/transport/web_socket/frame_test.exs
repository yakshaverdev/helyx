defmodule Helyx.Transport.WebSocket.FrameTest do
  # Decode bounds of one frame, inbound and outbound (docs/features/wire-protocol.md).
  use ExUnit.Case, async: true

  import Helyx.Test.WireClient, only: [parts: 1]

  alias Helyx.Transport.WebSocket.{Bounds, Frame}

  # 64 MiB of 64-bit words: heap bound for refused frames.
  @max_heap_words 8_388_608

  test "oversized nesting and integer payloads close with 4400 within the 64 MiB heap bound" do
    nines = &Enum.join(List.duplicate(String.duplicate("9", &1), &2), ",")
    over = String.duplicate("9", 1_025)
    assert {:close, 4400} = decode_bounded(String.duplicate("[", 26_214_400))
    assert {:close, 4400} = decode_bounded(~s({"type":"x","v":[#{nines.(1_262_592, 20)}]}))

    assert {:close, 4400} =
             decode_bounded(~s({"type":"x","v":[#{nines.(1_024, 25_000)},#{over}]}))
  end

  test "enforces object nesting, float overflow, duplicate-key, and value-count bounds" do
    # 5 values around nesting plus 2 per level (object and its key).
    nested = fn n ->
      ~s({"type":"x","v":) <> String.duplicate(~s({"":), n) <> "0" <> String.duplicate("}", n + 1)
    end

    assert {:frame, _} = Frame.decode(nested.(32_765), nil)
    assert {:close, 4400} = Frame.decode(nested.(32_766), nil)
    assert {:close, 4400} = Frame.decode(~s({"type":"x","v":1e400}), nil)
    assert {:close, 4400} = Frame.decode(~s({"type":"x","v":-1e400}), nil)

    # First of duplicate keys wins, matching JSON.decode/1.
    assert {:frame, %{"type" => "x", "v" => 1}} = Frame.decode(~s({"type":"x","v":1,"v":2}), nil)

    # Outbound frames admit more values than inbound frames.
    large = JSON.encode!(%{"type" => "x", "v" => List.duplicate(0, 65_536)})
    assert {:close, 4400} = Frame.decode(large, nil)
    assert {:frame, _frame} = Frame.decode(large, nil, :outbound)
  end

  test "accepts max Core answer frame, enforces wire integer_chars bound, and checks default JSON.decode/1" do
    # 8,189 zeros: 16,384 bytes of JSON and 8,206 values in the frame.
    answer = %{"" => List.duplicate(0, 8_189)}
    assert byte_size(JSON.encode!(answer)) == Helyx.Session.max_answer_bytes()
    assert :ok = Helyx.Session.check_answer(answer)
    params = %{"session" => "s", "ask_id" => "a", "answer" => answer}
    frame = %{"type" => "req", "id" => "1", "op" => "answer", "params" => params}
    assert {:frame, ^frame} = Frame.decode(JSON.encode!(frame), nil)

    max_chars = Bounds.get("integer_chars")
    assert max_chars == 1_024

    # Wire frames honor shared `integer_chars` (1,024 chars incl. sign) on both paths,
    # independent of Elixir 1.20.5+'s stricter 310-digit default JSON.decode/1 limit.
    for direction <- [:inbound, :outbound] do
      for raw <- [
            String.duplicate("9", 310),
            String.duplicate("9", 311),
            String.duplicate("9", max_chars),
            "-" <> String.duplicate("9", max_chars - 1)
          ] do
        expected = String.to_integer(raw)

        assert {:frame, %{"type" => "x", "v" => ^expected}} =
                 Frame.decode(~s({"type":"x","v":#{raw}}), nil, direction)
      end

      for over <- [String.duplicate("9", max_chars + 1), "-" <> String.duplicate("9", max_chars)] do
        assert {:close, 4400} = Frame.decode(~s({"type":"x","v":#{over}}), nil, direction)
      end
    end

    # Default JSON.decode/1 caps integers at 310 digits on Elixir 1.20.5+.
    assert {:ok, _} = JSON.decode(String.duplicate("9", 310))
    assert JSON.decode(String.duplicate("9", 311)) == {:error, {:integer_too_large, 311}}
  end

  # 5 values around the zeros; each decode takes ~1 GiB heap.
  @tag :slow
  test "an outbound frame of 38,797,312 values passes, and one value more closes with 4400" do
    zeros = &(~s({"type":"x","v":[) <> String.duplicate("0,", &1 - 1) <> "0]}")
    assert {:frame, %{"v" => v}} = Frame.decode(zeros.(38_797_307), nil, :outbound)
    assert length(v) == 38_797_307
    assert {:close, 4400} = Frame.decode(zeros.(38_797_308), nil, :outbound)
  end

  # Decodes chunked text parts in a process capped at @max_heap_words.
  defp decode_bounded(json) do
    parent = self()
    texts = parts(json)

    {pid, ref} =
      :erlang.spawn_opt(
        fn -> send(parent, {:decoded, self(), decode_parts(texts)}) end,
        [:monitor, max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]
      )

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 30_000
    assert reason == :normal
    assert_received {:decoded, ^pid, result}
    result
  end

  defp decode_parts(texts),
    do: Enum.reduce(texts, {:more, nil}, fn text, {:more, p} -> Frame.decode(text, p) end)
end
