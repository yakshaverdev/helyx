defmodule Helyx.JSON do
  @moduledoc false

  @max_integer_digits 100

  @doc "Maximum integer digit count accepted by `decode/1` (keeps JSON safe for Rust `serde_json`)."
  @spec max_integer_digits() :: pos_integer()
  def max_integer_digits, do: @max_integer_digits

  @spec decode(binary()) :: {:ok, term()} | {:error, term()}
  def decode(text) when is_binary(text) do
    case JSON.decode(text, :ok, integer: &decode_integer/1) do
      {value, :ok, ""} -> {:ok, value}
      {_value, :ok, rest} -> {:error, {:trailing_bytes, rest}}
      {:error, _reason} = error -> error
    end
  catch
    :throw, {:integer_too_large, digits} -> {:error, {:integer_too_large, digits}}
  end

  defp decode_integer(<<"-", rest::binary>> = bin), do: check_digits(bin, byte_size(rest))
  defp decode_integer(bin), do: check_digits(bin, byte_size(bin))

  defp check_digits(_bin, digits) when digits > @max_integer_digits,
    do: throw({:integer_too_large, digits})

  defp check_digits(bin, _digits), do: String.to_integer(bin)
end
