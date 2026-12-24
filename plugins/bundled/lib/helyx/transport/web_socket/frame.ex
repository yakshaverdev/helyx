defmodule Helyx.Transport.WebSocket.Frame do
  @moduledoc false

  alias Helyx.Transport.WebSocket.Bounds

  @max_request Bounds.get("request_bytes")
  @max_server_frame Bounds.get("server_frame_bytes")
  @max_inbound_depth 128
  @max_inbound_values 65_536

  @doc "The largest inbound client request frame in bytes."
  @spec max_request() :: pos_integer()
  def max_request, do: @max_request

  @doc "The largest outbound server frame in bytes."
  @spec max_server_frame() :: pos_integer()
  def max_server_frame, do: @max_server_frame

  def encode(frame), do: JSON.encode_to_iodata!(frame)

  def decode(text, direction \\ :inbound)

  def decode(text, :inbound) do
    if byte_size(text) > @max_request do
      {:close, 4413}
    else
      decode_inbound(text)
    end
  end

  def decode(text, :outbound) do
    if byte_size(text) > @max_server_frame do
      {:close, 4413}
    else
      case JSON.decode(text, :ok, string: &:binary.copy/1) do
        {%{"type" => type} = frame, :ok, ""} when is_binary(type) -> {:frame, frame}
        _ -> {:close, 4400}
      end
    end
  end

  # Copy strings so sub-binaries do not pin large frame buffers in other processes,
  # and cap container nesting and value count so wide or deep payloads reject in O(1) heap.
  defp decode_inbound(text) do
    case JSON.decode(text, {0, 0},
           string: &:binary.copy/1,
           array_start: &enter/1,
           array_push: &push_array/2,
           array_finish: &finish_array/2,
           object_start: &enter/1,
           object_push: &push_object/3,
           object_finish: &finish_object/2
         ) do
      {%{"type" => type} = frame, {0, _count}, ""} when is_binary(type) -> {:frame, frame}
      _ -> {:close, 4400}
    end
  catch
    :throw, :limit -> {:close, 4400}
  end

  defp enter({0, c}), do: {[], 1, bump(c, 1)}
  defp enter({_, @max_inbound_depth, _}), do: throw(:limit)
  defp enter({_, d, c}), do: {[], d + 1, c}

  defp push_array(elem, {acc, d, c}), do: {[elem | acc], d, bump(c, 1)}
  defp finish_array({acc, _, c}, {0, _}), do: {:lists.reverse(acc), {0, c}}
  defp finish_array({acc, _, c}, {old, d, _}), do: {:lists.reverse(acc), {old, d, c}}

  defp push_object(k, v, {acc, d, c}), do: {[{k, v} | acc], d, bump(c, 2)}
  defp finish_object({acc, _, c}, {0, _}), do: {:maps.from_list(acc), {0, c}}
  defp finish_object({acc, _, c}, {old, d, _}), do: {:maps.from_list(acc), {old, d, c}}

  defp bump(c, n) when c + n <= @max_inbound_values, do: c + n
  defp bump(_c, _n), do: throw(:limit)
end
