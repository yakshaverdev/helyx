defmodule Helyx.JSON do
  @moduledoc false

  # JSON.decode/1 raises SystemLimitError on huge integers; normalize to {:error, :system_limit}.
  @spec decode(binary()) :: {:ok, term()} | {:error, term()}
  def decode(text) do
    JSON.decode(text)
  rescue
    SystemLimitError -> {:error, :system_limit}
  end

  # Reject duplicate keys at any depth (JSON.decode/1 keeps first; JS keeps last).
  # Second pass runs only after decode/1 succeeds, so it cannot hit SystemLimitError.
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
