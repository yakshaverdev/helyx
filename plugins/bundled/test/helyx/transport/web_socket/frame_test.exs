defmodule Helyx.Transport.WebSocket.FrameTest do
  # Decode bounds of one frame, inbound and outbound (docs/features/wire-protocol.md).
  use ExUnit.Case, async: true

  alias Helyx.Transport.WebSocket.Frame

  # 64 MiB of 64-bit words: heap bound for refused frames.
  @max_heap_words 8_388_608

  test "oversized nesting, wide objects, and integer payloads close with 4400 within 64 MiB heap" do
    nines = &Enum.join(List.duplicate(String.duplicate("9", &1), &2), ",")
    over = String.duplicate("9", 311)
    wide = ~s({"type":"x","v":[) <> String.duplicate("{},", 8_000_000) <> "{}]}"
    assert {:close, 4400} = decode_bounded(String.duplicate("[", 26_214_400))
    assert {:close, 4400} = decode_bounded(wide)
    assert {:close, 4400} = decode_bounded(~s({"type":"x","v":[#{nines.(1_262_592, 20)}]}))

    assert {:close, 4400} =
             decode_bounded(~s({"type":"x","v":[#{nines.(310, 25_000)},#{over}]}))
  end

  test "enforces inbound depth/value bounds while keeping outbound server frames uncapped" do
    # Outer object is depth 1; 127 nested objects reach depth 128; 128 nested objects exceed it.
    nested = fn n ->
      ~s({"type":"x","v":) <> String.duplicate(~s({"":), n) <> "0" <> String.duplicate("}", n + 1)
    end

    assert {:frame, _} = Frame.decode(nested.(127))
    assert {:close, 4400} = Frame.decode(nested.(128))
    # Outbound frames do not apply the inbound depth cap so deep tool arguments still decode.
    assert {:frame, _} = Frame.decode(nested.(128), :outbound)

    assert {:close, 4400} = Frame.decode(~s({"type":"x","v":1e400}))
    assert {:close, 4400} = Frame.decode(~s({"type":"x","v":-1e400}))

    # First of duplicate keys wins, matching JSON.decode/1.
    assert {:frame, %{"type" => "x", "v" => 1}} = Frame.decode(~s({"type":"x","v":1,"v":2}))

    # Inbound value cap (65,536): 5 envelope values + 65,531 zeros fits; 65,532 closes 4400.
    zeros = &(~s({"type":"x","v":[) <> String.duplicate("0,", &1 - 1) <> "0]}")
    assert {:frame, _} = Frame.decode(zeros.(65_531))
    assert {:close, 4400} = Frame.decode(zeros.(65_532))
    assert {:frame, _} = Frame.decode(zeros.(65_532), :outbound)

    # Inbound frames over max_request close with 4413; outbound admits larger server frames.
    over_req = ~s({"type":"x","v":"#{String.duplicate("a", Frame.max_request())}"})
    assert {:close, 4413} = Frame.decode(over_req)
    assert {:frame, %{"type" => "x"}} = Frame.decode(over_req, :outbound)
  end

  test "accepts max Core answer/UIBlock depth and enforces native 310-digit JSON integer limit" do
    # 8,189 zeros: 16,384 bytes of JSON.
    answer = %{"" => List.duplicate(0, 8_189)}
    assert byte_size(JSON.encode!(answer)) == Helyx.Session.max_answer_bytes()
    assert :ok = Helyx.Session.check_answer(answer)
    params = %{"session" => "s", "ask_id" => "a", "answer" => answer}
    frame = %{"type" => "req", "id" => "1", "op" => "answer", "params" => params}
    assert {:frame, ^frame} = Frame.decode(JSON.encode!(frame))

    # Core caps answer and UIBlock container nesting at 64, well below the 128-level wire limit,
    # while leaving tool schemas (Input.json_object/2) uncapped in depth.
    nest = fn n -> Enum.reduce(1..n, 0, fn _, acc -> %{"a" => acc} end) end
    deep_ok = nest.(64)
    deep_over = nest.(65)
    assert :ok = Helyx.Session.check_answer(deep_ok)
    assert {:error, :invalid_answer} = Helyx.Session.check_answer(deep_over)
    assert :ok = Helyx.Session.Input.json_object(deep_over, 16_384)

    ans_frame = %{
      "type" => "req",
      "id" => "1",
      "op" => "answer",
      "params" => %{"session" => "s", "ask_id" => "a", "answer" => deep_ok}
    }

    assert {:frame, ^ans_frame} = Frame.decode(JSON.encode!(ans_frame))

    block_ok = %{"kind" => "k", "text" => "t", "d" => nest.(63)}
    block_over = %{"kind" => "k", "text" => "t", "d" => nest.(64)}
    assert {:ok, ^block_ok} = Helyx.UIBlock.check(block_ok)
    assert :error = Helyx.UIBlock.check(block_over)
    ev_frame = %{"type" => "event", "sub" => "0", "event" => %{"data" => %{"block" => block_ok}}}
    assert {:frame, ^ev_frame} = Frame.decode(JSON.encode!(ev_frame), :outbound)

    for direction <- [:inbound, :outbound] do
      for raw <- [String.duplicate("9", 310), "-" <> String.duplicate("9", 310)] do
        expected = String.to_integer(raw)

        assert {:frame, %{"type" => "x", "v" => ^expected}} =
                 Frame.decode(~s({"type":"x","v":#{raw}}), direction)
      end

      for over <- [String.duplicate("9", 311), "-" <> String.duplicate("9", 311)] do
        assert {:close, 4400} = Frame.decode(~s({"type":"x","v":#{over}}), direction)
      end
    end
  end

  # Decodes one frame in a process capped at @max_heap_words.
  defp decode_bounded(json) do
    parent = self()

    {pid, ref} =
      :erlang.spawn_opt(
        fn -> send(parent, {:decoded, self(), Frame.decode(json)}) end,
        [:monitor, max_heap_size: %{size: @max_heap_words, kill: true, error_logger: false}]
      )

    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 30_000
    assert reason == :normal
    assert_received {:decoded, ^pid, result}
    result
  end
end
