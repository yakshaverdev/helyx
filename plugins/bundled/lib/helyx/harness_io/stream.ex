defmodule Helyx.HarnessIO.Stream do
  @moduledoc false
  # Bounded `\n`-delimited stdio line buffer shared by harness providers and stdio MCP servers.
  @derive {Inspect, except: [:env]}
  defstruct port: nil, buffer: [], size: 0, terminal: nil, closing: nil, handles: [], env: []

  @line_max_bytes 16 * 1024 * 1024

  def line_max_bytes, do: @line_max_bytes

  def next_line(%__MODULE__{buffer: buffer, size: size} = stream, data) do
    case :binary.split(data, "\n") do
      [part | _] when size + byte_size(part) > @line_max_bytes ->
        {:error, :line_over_limit}

      [part] ->
        {:more, %{stream | buffer: [buffer, part], size: size + byte_size(part)}}

      [part, rest] ->
        line = IO.iodata_to_binary([buffer, part])
        {:line, line, rest, %{stream | buffer: [], size: 0}}
    end
  end
end
