defmodule Helyx.Client.Wire.Writer do
  @moduledoc false

  alias Helyx.Transport.WebSocket.Frame

  @type item :: map() | {:pong, binary()}

  @spec start_link(:gen_tcp.socket(), term()) :: pid()
  def start_link(socket, ws) do
    conn = self()
    spawn_link(fn -> loop(conn, socket, ws) end)
  end

  @spec write(pid(), [item()], term()) :: :ok
  def write(writer, items, done) do
    send(writer, {:write, items, done})
    :ok
  end

  defp loop(conn, socket, ws) do
    receive do
      {:write, items, done} ->
        case send_all(items, socket, ws) do
          {:ok, ws} ->
            send(conn, done)
            loop(conn, socket, ws)

          {:error, _reason} ->
            send(conn, :write_failed)
        end
    end
  end

  defp send_all(items, socket, ws) do
    Enum.reduce_while(items, {:ok, ws}, fn item, {:ok, ws} ->
      case send_item(item, socket, ws) do
        {:ok, ws} -> {:cont, {:ok, ws}}
        error -> {:halt, error}
      end
    end)
  end

  defp send_item({:pong, payload}, socket, ws),
    do: send_frame(socket, ws, {:pong, payload})

  defp send_item(frame, socket, ws),
    do: send_frame(socket, ws, {:text, IO.iodata_to_binary(Frame.encode(frame))})

  @chunk_bytes 65_536

  defp send_frame(socket, ws, frame) do
    case Mint.WebSocket.encode(ws, frame) do
      {:ok, ws, bytes} ->
        case send_chunks(socket, IO.iodata_to_binary(bytes)) do
          :ok -> {:ok, ws}
          {:error, _reason} = error -> error
        end

      {:error, _ws, reason} ->
        {:error, reason}
    end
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
end
