defmodule Helyx.JSON do
  @moduledoc false

  # Elixir >= 1.19.7 rejects integers over 310 digits with {:error, {:integer_too_large, n}}.
  # Keep the SystemLimitError rescue so the `~> 1.19` library range still normalizes huge
  # integers on Elixir 1.19.0..1.19.6.
  @spec decode(binary()) :: {:ok, term()} | {:error, term()}
  def decode(text) do
    JSON.decode(text)
  rescue
    SystemLimitError -> {:error, :system_limit}
  end

  # Reject duplicate keys at any depth (JSON.decode/1 keeps first; JS keeps last).
  # Second pass runs only after decode/1 succeeds, so oversized integers are already rejected.
  @spec decode(binary(), :unique_keys) :: {:ok, term()} | {:error, term()}
  def decode(text, :unique_keys) do
    with {:ok, value} <- decode(text) do
      JSON.decode(text, :ok, object_finish: &unique/2)
      {:ok, value}
    end
  catch
    :throw, :duplicate_key -> {:error, :duplicate_key}
  end

  defp unique(pairs, acc) do
    map = Map.new(pairs)
    if map_size(map) == length(pairs), do: {map, acc}, else: throw(:duplicate_key)
  end
end
