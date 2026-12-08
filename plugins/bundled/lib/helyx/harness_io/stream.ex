defmodule Helyx.HarnessIO.Stream do
  @moduledoc false
  # Shared stdio line stream used by harness providers (`Helyx.HarnessIO`) and
  # stdio MCP servers (`Helyx.Tool.MCP.Server`). Only each incoming chunk is
  # scanned for `\n`; partial lines stay as iodata so long lines cost one pass.
  # A complete or partial line over `@line_max_bytes` fails with `:line_over_limit`.
  @derive {Inspect, except: [:env]}
  defstruct port: nil, buffer: [], size: 0, terminal: nil, closing: nil, handles: [], env: []

  @line_max_bytes 16 * 1024 * 1024

  def line_max_bytes, do: @line_max_bytes

  # Extracts the next `\n`-terminated line from `{stream, data}` within
  # `@line_max_bytes`. Returns `{:line, line, rest, stream}`, `{:more, stream}`,
  # or `{:error, :line_over_limit}`.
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
