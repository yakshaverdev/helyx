defmodule Helyx.Transport.WebSocket.Bounds do
  @moduledoc false

  @path Path.expand("../../../../../../test/fixtures/wire/bounds.json", __DIR__)
  @external_resource @path
  @bounds @path |> File.read!() |> Helyx.JSON.decode() |> elem(1)
  @codes Enum.map(@bounds["error_codes"], &String.to_atom/1)

  @spec get(String.t()) :: pos_integer()
  def get(key) when key not in ~w(deadlines_ms error_codes), do: Map.fetch!(@bounds, key)

  @doc "The deadline of `op` in milliseconds, or that of an op with no row."
  @spec deadline(String.t()) :: pos_integer()
  def deadline(op), do: Map.get(@bounds["deadlines_ms"], op, @bounds["deadlines_ms"]["default"])

  @spec error_codes() :: [atom()]
  def error_codes, do: @codes
end
