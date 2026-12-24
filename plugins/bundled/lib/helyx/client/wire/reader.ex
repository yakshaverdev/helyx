defmodule Helyx.Client.Wire.Reader do
  @moduledoc false
  # Linear-time RFC 6455 unmasked server-frame reader.
  # Rejects oversized frames at header parse time and coalesces small TCP reads
  # and WebSocket fragments into fixed-size blocks so memory and copying stay O(n).

  alias Helyx.Transport.WebSocket.Frame

  @handshake_max_frame 65_536
  @block_bytes 65_536

  defstruct head: "",
            buf: {[], [], 0},
            buffered: 0,
            need: nil,
            max_frame: Frame.max_server_frame(),
            frag: nil

  @type t :: %__MODULE__{}
  @type message ::
          {:text, binary()} | {:ping, binary()} | {:close, non_neg_integer() | nil, binary()}

  @spec handshake_max_frame() :: pos_integer()
  def handshake_max_frame, do: @handshake_max_frame

  @spec new(pos_integer()) :: t()
  def new(max_frame \\ Frame.max_server_frame()), do: %__MODULE__{max_frame: max_frame}

  @spec set_max_frame(t(), pos_integer()) :: t()
  def set_max_frame(%__MODULE__{} = reader, max_frame), do: %{reader | max_frame: max_frame}

  @spec read(t(), binary()) ::
          {:ok, [message()], t()} | {:partial, [message()], t()} | :broken
  def read(%__MODULE__{} = reader, ""), do: {:ok, [], reader}

  def read(%__MODULE__{} = reader, bytes) do
    reader = %{
      reader
      | buf: push_block(reader.buf, bytes),
        buffered: reader.buffered + byte_size(bytes)
    }

    drain(reader, [])
  end

  defp drain(%{need: nil} = reader, acc) do
    if reader.buffered < 2 do
      {:ok, Enum.reverse(acc), reader}
    else
      parse_header(reader, acc)
    end
  end

  defp drain(%{need: {header_len, fin, opcode, payload_len}} = reader, acc) do
    total = header_len + payload_len

    if reader.buffered < total do
      {:ok, Enum.reverse(acc), reader}
    else
      buf = flatten(reader)
      <<_hdr::binary-size(^header_len), payload::binary-size(^payload_len), rest::binary>> = buf
      next = %{reader | head: rest, buf: {[], [], 0}, buffered: byte_size(rest), need: nil}
      emit(fin, opcode, payload, next, acc)
    end
  end

  defp parse_header(reader, acc) do
    # Flatten at most the front bytes needed to inspect the 2..10 byte RFC 6455 header.
    reader = ensure_head(reader)

    case decode_header(reader.head, reader.max_frame, reader.frag) do
      :more ->
        {:ok, Enum.reverse(acc), reader}

      :broken ->
        fail(acc, reader)

      {:ok, need} ->
        drain(%{reader | need: need}, acc)
    end
  end

  defp ensure_head(%{head: head, buf: {blocks, cur, _}} = reader)
       when byte_size(head) < 10 and (blocks != [] or cur != []) do
    buf = flatten(reader)
    %{reader | head: buf, buf: {[], [], 0}}
  end

  defp ensure_head(reader), do: reader

  defp flatten(%{head: head, buf: {[], [], 0}}), do: head
  defp flatten(%{head: "", buf: {[single], [], 0}}), do: single
  defp flatten(%{head: "", buf: {[], [single], _}}), do: single

  defp flatten(%{head: head, buf: {blocks, cur, _}}),
    do: IO.iodata_to_binary([head, Enum.reverse(blocks), Enum.reverse(cur)])

  # Server-to-client frames must have RSV=0 and MASK=0.
  defp decode_header(<<_fin::1, rsv::3, _op::4, _mask::1, _len::7, _::binary>>, _max, _frag)
       when rsv != 0,
       do: :broken

  defp decode_header(<<_fin::1, 0::3, _op::4, 1::1, _len::7, _::binary>>, _max, _frag),
    do: :broken

  defp decode_header(<<fin::1, 0::3, op::4, 0::1, len::7, rest::binary>>, max, frag) do
    with {:ok, header_len, payload_len} <- payload_len(len, rest),
         :ok <- validate_header(fin, op, payload_len, max, frag) do
      {:ok, {header_len, fin, op, payload_len}}
    end
  end

  # RFC 6455 §5.2: payload lengths must use the minimal representation, and 64-bit MSB must be 0.
  defp payload_len(len, _rest) when len < 126, do: {:ok, 2, len}
  defp payload_len(126, <<len::16, _::binary>>) when len >= 126, do: {:ok, 4, len}
  defp payload_len(126, <<_len::16, _::binary>>), do: :broken
  defp payload_len(126, _rest), do: :more
  defp payload_len(127, <<0::1, len::63, _::binary>>) when len >= 65_536, do: {:ok, 10, len}
  defp payload_len(127, <<_::64, _::binary>>), do: :broken
  defp payload_len(127, _rest), do: :more

  defp validate_header(1, op, len, _max, _frag) when op in [8, 9, 10] and len <= 125, do: :ok
  defp validate_header(_fin, op, _len, _max, _frag) when op in [8, 9, 10], do: :broken

  defp validate_header(_fin, 1, len, max, nil) when len <= max, do: :ok
  defp validate_header(_fin, 0, len, max, {_buf, bytes}) when bytes + len <= max, do: :ok
  defp validate_header(_fin, _op, _len, _max, _frag), do: :broken

  defp emit(1, 9, payload, reader, acc), do: drain(reader, [{:ping, payload} | acc])
  defp emit(1, 10, _payload, reader, acc), do: drain(reader, acc)

  defp emit(1, 8, "", reader, acc), do: drain(reader, [{:close, 1000, ""} | acc])

  defp emit(1, 8, <<code::16, reason::binary>>, reader, acc) do
    if valid_close_code?(code) and String.valid?(reason),
      do: drain(reader, [{:close, code, reason} | acc]),
      else: fail(acc, reader)
  end

  defp emit(1, 8, _one_byte, reader, acc), do: fail(acc, reader)

  defp emit(1, 1, payload, reader, acc), do: drain(reader, [{:text, payload} | acc])

  defp emit(0, 1, payload, reader, acc),
    do: drain(%{reader | frag: {push_block({[], [], 0}, payload), byte_size(payload)}}, acc)

  defp emit(0, 0, "", reader, acc), do: drain(reader, acc)

  defp emit(0, 0, payload, %{frag: {buf, bytes}} = reader, acc),
    do: drain(%{reader | frag: {push_block(buf, payload), bytes + byte_size(payload)}}, acc)

  defp emit(1, 0, payload, %{frag: {buf, _bytes}} = reader, acc) do
    {blocks, cur, _cur_bytes} = push_block(buf, payload)
    text = IO.iodata_to_binary([Enum.reverse(blocks), Enum.reverse(cur)])
    drain(%{reader | frag: nil}, [{:text, text} | acc])
  end

  # Coalesce small chunks into >= @block_bytes binaries so 1-byte TCP reads and
  # tiny continuations keep list metadata bounded while copying stays strictly O(n).
  defp push_block(buf, ""), do: buf

  defp push_block({blocks, cur, cur_bytes}, chunk) do
    next_cur = [chunk | cur]
    next_bytes = cur_bytes + byte_size(chunk)

    if next_bytes >= @block_bytes do
      {[IO.iodata_to_binary(Enum.reverse(next_cur)) | blocks], [], 0}
    else
      {blocks, next_cur, next_bytes}
    end
  end

  # RFC 6455 §7.4.1 + IANA registered close codes (1000-1003, 1007-1014, 3000-4999).
  defp valid_close_code?(code)
       when code in [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014],
       do: true

  defp valid_close_code?(code) when code in 3000..4999, do: true
  defp valid_close_code?(_code), do: false

  defp fail([], _reader), do: :broken
  defp fail(acc, reader), do: {:partial, Enum.reverse(acc), reader}
end
