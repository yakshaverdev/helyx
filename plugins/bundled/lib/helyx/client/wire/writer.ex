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

  # Send multi-part frames contiguously so no pong interleaves between parts.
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

  defp send_item(frame, socket, ws) do
    Enum.reduce_while(Frame.encode(frame), {:ok, ws}, fn text, {:ok, ws} ->
      case send_frame(socket, ws, {:text, IO.iodata_to_binary(text)}) do
        {:ok, ws} -> {:cont, {:ok, ws}}
        error -> {:halt, error}
      end
    end)
  end

  defp send_frame(socket, ws, frame) do
    case Mint.WebSocket.encode(ws, frame) do
      {:ok, ws, bytes} ->
        case :gen_tcp.send(socket, bytes) do
          :ok -> {:ok, ws}
          {:error, _reason} = error -> error
        end

      {:error, _ws, reason} ->
        {:error, reason}
    end
  end
end
