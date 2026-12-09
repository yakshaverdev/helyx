defmodule Helyx.Transport.WebSocket.Outbound do
  @moduledoc false

  alias Helyx.Transport.WebSocket.{Bounds, Frame}

  @max_bytes Bounds.get("outbound_queue_bytes")

  @enforce_keys [:conn, :bytes]
  defstruct @enforce_keys

  def new(conn), do: %__MODULE__{conn: conn, bytes: :atomics.new(1, signed: true)}

  def add(out, frame), do: put(out, frame, &{:out, &1, &2})

  def reply(out, id, result) do
    writer = self()
    put(out, res(id, result), &{:reply, writer, id, &1, &2})
  end

  @texts %{
    "bad_params" => "a param is missing, of the wrong type, or unknown",
    "busy" => "too many requests in flight",
    "unknown_op" => "unknown operation",
    "unknown_sub" => "no such subscription",
    "too_many_subscriptions" => "too many subscriptions",
    "session_not_found" => "no such session runs",
    "timeout" => "the operation passed its deadline",
    "failed" => "the operation failed",
    "no_public_listener" => "the server has no public listener"
  }

  def error(code), do: {:error, code, Map.fetch!(@texts, code)}

  def transport_code?(code), do: Map.has_key?(@texts, code)

  def res(id, {:ok, result}), do: %{"type" => "res", "id" => id, "ok" => true, "result" => result}

  def res(id, {:error, code, text}),
    do: %{
      "type" => "res",
      "id" => id,
      "ok" => false,
      "error" => %{"code" => code, "text" => text}
    }

  def slot(out) do
    send(out.conn, {:slot, self()})

    receive do
      :slot -> :ok
    end
  end

  def acked(out), do: send(out.conn, {:acked, self()})

  def close(out, code), do: send(out.conn, {:close, code})

  def taken(out, size), do: :atomics.sub(out.bytes, 1, size)

  defp put(out, frame, message) do
    # Convert iodata to binary so frames pass to the connection by reference rather than copying.
    texts = frame |> Frame.encode() |> Enum.map(&IO.iodata_to_binary/1)
    size = Enum.sum_by(texts, &byte_size/1)

    if :atomics.add_get(out.bytes, 1, size) - size > @max_bytes do
      close(out, 4408)
      :full
    else
      send(out.conn, message.(texts, size))
      :ok
    end
  end
end
