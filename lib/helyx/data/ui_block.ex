defmodule Helyx.UIBlock do
  @moduledoc """
  The check and the cut of a UI block (ADR 0011, `docs/features/ui-blocks.md`).

  A UI block is a JSON object with string keys: `"kind"`, a name of 1 to 64
  bytes of `a`-`z`, `0`-`9`, and `_`; `"text"`, its fallback text; `"cut"`,
  a boolean when present; and the fields of its kind, which Core does not
  read. Its bound is
  `Helyx.Message.max_result_bytes/0` bytes of JSON encode. A block over the
  bound becomes `%{"kind" => kind, "text" => cut_text, "cut" => true}`.
  """

  alias Helyx.Message
  alias Helyx.Session.Input

  @type t :: %{required(String.t()) => term()}

  @max_bytes Message.max_result_bytes()
  @max_depth 64
  @max_result_blocks 8
  @max_kind_bytes 64
  @cut_marker "\n[… cut …]\n"

  @doc "The byte bound of the JSON encode of one UI block."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "The most UI blocks of one tool result."
  @spec max_result_blocks() :: pos_integer()
  def max_result_blocks, do: @max_result_blocks

  @doc """
  Checks the UI blocks of a tool result: a list of at most
  #{@max_result_blocks} blocks that `check/1` takes. `{:ok, blocks}` with
  each block over the bound cut, or `:error`.
  """
  @spec check_list(term()) :: {:ok, [t()]} | :error
  def check_list(blocks) when is_list(blocks) and length(blocks) <= @max_result_blocks,
    do: check_each(blocks, [])

  def check_list(_blocks), do: :error

  defp check_each([], acc), do: {:ok, Enum.reverse(acc)}

  defp check_each([block | rest], acc) do
    with {:ok, block} <- check(block), do: check_each(rest, [block | acc])
  end

  @doc """
  Checks one UI block. `{:ok, block}` for a block within the bound,
  `{:ok, cut}` for one over it, and `:error` for a value that is not a UI
  block: not a map with string keys, an envelope that fails `envelope?/1`,
  a string that is not valid UTF-8, an integer of more than
  `Helyx.JSON.max_integer_digits/0` digits, or a term that is not JSON
  (`docs/features/ui-blocks.md`).
  """
  @spec check(term()) :: {:ok, t()} | :error
  def check(value) when is_map(value) and not is_struct(value) do
    with true <- envelope?(value),
         true <- Input.json_value?(value, 0, @max_depth),
         {:ok, bytes} <- Message.encoded_size(value) do
      if bytes <= @max_bytes, do: {:ok, value}, else: {:ok, cut(value)}
    else
      _ -> :error
    end
  end

  def check(_value), do: :error

  @doc """
  Whether `map` has the envelope of a UI block: a valid `"kind"`, a string
  `"text"`, and `"cut"` absent or a boolean. It does not check UTF-8 or the
  fields of the kind: `check/1` and the ask check do.
  """
  @spec envelope?(map()) :: boolean()
  def envelope?(%{"kind" => kind, "text" => text} = map) when is_binary(text) do
    kind?(kind) and (not is_map_key(map, "cut") or is_boolean(map["cut"]))
  end

  def envelope?(_map), do: false

  defp kind?(kind) when is_binary(kind) and byte_size(kind) in 1..@max_kind_bytes,
    do: kind |> :binary.bin_to_list() |> Enum.all?(&(&1 in ?a..?z or &1 in ?0..?9 or &1 == ?_))

  defp kind?(_kind), do: false

  defp cut(%{"kind" => kind, "text" => text}) do
    empty = %{"kind" => kind, "text" => "", "cut" => true}

    case Message.encoded_size(%{empty | "text" => text}) do
      {:ok, bytes} when bytes <= @max_bytes ->
        %{empty | "text" => text}

      _over ->
        total = byte_size(text)
        best = search_fit(empty, text, total, 0, div(min(total, @max_bytes), 2), 0)
        %{empty | "text" => build_cut(text, total, best)}
    end
  end

  defp search_fit(_empty, _text, _total, low, high, best) when low > high, do: best

  defp search_fit(empty, text, total, low, high, best) do
    mid = div(low + high, 2)

    case Message.encoded_size(%{empty | "text" => build_cut(text, total, mid)}) do
      {:ok, bytes} when bytes <= @max_bytes ->
        search_fit(empty, text, total, mid + 1, high, mid)

      _over ->
        search_fit(empty, text, total, low, mid - 1, best)
    end
  end

  defp build_cut(text, total, half) do
    head = text |> binary_part(0, half) |> String.replace_invalid("")
    tail = text |> binary_part(total - half, half) |> String.replace_invalid("")
    kept = byte_size(head) + byte_size(tail)
    IO.iodata_to_binary([notice(kept, total), head, @cut_marker, tail])
  end

  defp notice(kept, total), do: "[cut to #{kept} of #{total} bytes, start and end kept]\n"
end
