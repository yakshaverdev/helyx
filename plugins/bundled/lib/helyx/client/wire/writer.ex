defmodule Helyx.Client.Wire.Writer do
  @moduledoc false

  alias Helyx.Transport.WebSocket.Frame

  @type item :: map() | {:pong, binary()}

  @chunk_bytes 65_536

  @spec start_link(:gen_tcp.socket(), term()) :: pid()
  def start_link(socket, _ws \\ nil) do
    conn = self()
    spawn_link(fn -> loop(conn, socket) end)
  end

  @spec write(pid(), [item()], term()) :: :ok
  def write(writer, items, done) do
    send(writer, {:write, items, done})
    :ok
  end

  @doc false
  @spec encode_frame({:text | :pong, binary()}) :: iodata()
  def encode_frame({:text, payload}), do: masked_frame(1, payload)
  def encode_frame({:pong, payload}), do: masked_frame(10, payload)

  defp loop(conn, socket) do
    receive do
      {:write, items, done} ->
        case send_all(items, socket) do
          :ok ->
            send(conn, done)
            loop(conn, socket)

          {:error, _reason} ->
            send(conn, :write_failed)
        end
    end
  end

  defp send_all(items, socket) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case send_item(item, socket) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp send_item({:pong, payload}, socket),
    do: send_frame(socket, {:pong, payload})

  defp send_item(frame, socket),
    do: send_frame(socket, {:text, IO.iodata_to_binary(Frame.encode(frame))})

  defp send_frame(socket, frame) do
    send_chunks(socket, IO.iodata_to_binary(encode_frame(frame)))
  end

  # Write in 64 KiB slices so `:gen_tcp` triggers `send_timeout` on a stalled peer
  # mid-frame instead of queuing an entire multi-megabyte binary in `inet_drv`.
  defp send_chunks(socket, <<chunk::binary-size(@chunk_bytes), rest::binary>>) do
    case :gen_tcp.send(socket, chunk) do
      :ok -> send_chunks(socket, rest)
      error -> error
    end
  end

  defp send_chunks(socket, rest), do: :gen_tcp.send(socket, rest)

  defp masked_frame(opcode, payload) do
    mask = :crypto.strong_rand_bytes(4)
    size = byte_size(payload)
    [<<1::1, 0::3, opcode::4>>, payload_length(size), mask, xor_mask(mask, payload, size)]
  end

  defp payload_length(size) when size < 126, do: <<1::1, size::7>>
  defp payload_length(size) when size < 65_536, do: <<1::1, 126::7, size::16>>
  defp payload_length(size), do: <<1::1, 127::7, size::64>>

  defp xor_mask(_mask, "", 0), do: ""

  defp xor_mask(mask, data, size) do
    key = binary_part(:binary.copy(mask, div(size + 3, 4)), 0, size)
    :crypto.exor(data, key)
  end
end
