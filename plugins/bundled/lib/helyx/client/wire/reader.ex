defmodule Helyx.Client.Wire.Reader do
  @moduledoc false

  alias Helyx.Transport.WebSocket.Frame

  @max_frame Frame.max_frame()

  # Bound unread bytes before Mint allocates a full frame (4x leaves headroom for headers and chunking).
  @max_buffer 4 * @max_frame

  @type message ::
          {:text, binary()} | {:ping, binary()} | {:close, non_neg_integer() | nil, binary()}

  def read(ws, bytes) do
    case read(ws, bytes, 0) do
      {:ok, messages, ws, _pending} -> {:ok, messages, ws}
      other -> other
    end
  end

  def read(ws, bytes, pending) do
    pending = pending + byte_size(bytes)
    if pending > @max_buffer, do: :broken, else: decode(ws, bytes, pending)
  end

  defp decode(ws, bytes, pending) do
    case Mint.WebSocket.decode(ws, bytes) do
      {:ok, ws, []} -> {:ok, [], ws, pending}
      {:ok, ws, frames} -> decode_frames(frames, ws)
      {:error, _ws, _reason} -> :broken
    end
  end

  defp decode_frames(frames, ws) do
    case frames(frames, ws, []) do
      {:ok, messages, ws} -> {:ok, messages, ws, 0}
      other -> other
    end
  end

  defp frames([], ws, acc), do: {:ok, Enum.reverse(acc), ws}

  defp frames([frame | rest], ws, acc) do
    case message(frame) do
      :skip -> frames(rest, ws, acc)
      :broken -> partial(acc, ws)
      message -> frames(rest, ws, [message | acc])
    end
  end

  defp partial([], _ws), do: :broken
  defp partial(acc, ws), do: {:partial, Enum.reverse(acc), ws}

  defp message({:text, text}) when byte_size(text) <= @max_frame, do: {:text, text}
  defp message({:ping, data}) when byte_size(data) <= 125, do: {:ping, data}
  defp message({:pong, data}) when byte_size(data) <= 125, do: :skip
  defp message({:close, code, reason}), do: {:close, code, reason}
  defp message(_frame), do: :broken
end
