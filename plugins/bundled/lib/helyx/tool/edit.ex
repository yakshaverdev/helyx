defmodule Helyx.Tool.Edit do
  @moduledoc """
  Replaces one occurrence of text in a file. The search text must appear
  exactly once; zero or several matches is an error and the file is
  untouched. With no exact match, the text is matched again after Unicode
  NFKC, quote, dash, line end, and trailing space normalization; only the
  matched range changes, and the new text takes the file's line ends. A BOM
  is text, so an `old_text` that names it replaces it. See
  `docs/features/fuzzy-edit.md`. The result carries a `diff` UI block of the
  change, over the changed lines and their context (`docs/features/diff-blocks.md`).
  """

  @behaviour Helyx.Tool

  alias Helyx.Tool.Args

  @impl true
  def name, do: "edit"

  @impl true
  def description do
    "Replace old_text with new_text in a file. old_text must match exactly once, " <>
      "so include enough surrounding lines to make it unique."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "File path, absolute or relative to the working directory"
        },
        "old_text" => %{
          "type" => "string",
          "minLength" => 1,
          "description" => "Exact text to replace"
        },
        "new_text" => %{"type" => "string", "description" => "Replacement text"}
      },
      "required" => ["path", "old_text", "new_text"]
    }
  end

  @impl true
  def run(_args, nil), do: {:error, "no working directory is set for this session"}

  def run(args, cwd) do
    with {:ok, args} <- Args.check(args, parameters()) do
      path = args["path"]
      new = args["new_text"]
      full = Path.expand(path, cwd)

      with :ok <- check_protected(full, path),
           {:ok, text} <- read(full, path),
           {:ok, from, to, new} <- locate(text, args["old_text"], new, path),
           block = diff(path, text, from, to, new),
           :ok <- write(full, splice(text, from, to, new), path) do
        {:ok, "Edited #{path}", [block]}
      end
    end
  end

  defp diff(path, text, from, to, new) do
    {old_window, new_window, first} = window(text, from, to, new)
    Helyx.Diff.block(path, old_window, new_window, first)
  end

  # Diff only the changed lines + context window rather than the whole file.
  defp window(text, from, to, new) do
    {start, line, starts} = start_of_line(text, from)
    stop = next_line(text, if(to > from, do: to - 1, else: from))
    tail = context_after(text, stop)
    before = if starts == [], do: start, else: elem(List.last(starts), 0)

    {binary_part(text, before, tail - before),
     binary_part(text, before, from - before) <> new <> binary_part(text, to, tail - to),
     line - length(starts)}
  end

  defp start_of_line(text, p) do
    p = min(p, max(byte_size(text) - 1, 0))
    start_of_line(text, 0, 1, p, [])
  end

  defp start_of_line(text, start, line, p, starts) do
    next = next_line(text, start)

    if next > start and next <= p,
      do:
        start_of_line(
          text,
          next,
          line + 1,
          p,
          Enum.take([{start, line} | starts], Helyx.Diff.context_lines())
        ),
      else: {start, line, starts}
  end

  defp next_line(text, offset) do
    case :binary.match(text, "\n", scope: {offset, byte_size(text) - offset}) do
      {at, 1} -> at + 1
      :nomatch -> byte_size(text)
    end
  end

  defp context_after(text, offset), do: context_after(text, offset, Helyx.Diff.context_lines())

  defp context_after(_text, offset, 0), do: offset

  defp context_after(text, offset, count) do
    case next_line(text, offset) do
      ^offset -> offset
      next -> context_after(text, next, count - 1)
    end
  end

  defp locate(text, old, new, path) do
    case find(text, old) do
      {:one, pos, len} -> {:ok, pos, pos + len, new}
      :none -> locate_normalized(text, old, line_ends(new, text), path)
      :many -> ambiguous(path)
    end
  end

  defp line_ends(new, text) do
    case next_line(text) do
      {_line, 2, _rest} -> String.replace(new, ["\r\n", "\n"], "\r\n")
      _lf -> new
    end
  end

  defp locate_normalized(text, old, new, path) do
    with norm_old when norm_old != "" <- normalize(old),
         norm = normalize(text),
         {:one, pos, len} <- find(norm, norm_old),
         {:ok, from} <- offset(text, norm, 0, 0, pos, :start),
         {:ok, to} <- offset(text, norm, 0, 0, pos + len, :end) do
      {:ok, from, to, new}
    else
      :many -> ambiguous(path)
      _not_found -> {:error, "old_text not found in #{path}"}
    end
  end

  defp ambiguous(path),
    do: {:error, "old_text matches more than once in #{path}; make it unique"}

  defp find(haystack, needle) do
    case :binary.match(haystack, needle) do
      :nomatch ->
        :none

      {pos, len} ->
        # Restart at `pos + 1` (not `pos + len`) to catch overlapping duplicate matches.
        scope = {pos + 1, byte_size(haystack) - pos - 1}

        if :binary.match(haystack, needle, scope: scope) == :nomatch,
          do: {:one, pos, len},
          else: :many
    end
  end

  defp splice(text, from, to, new),
    do: binary_part(text, 0, from) <> new <> binary_part(text, to, byte_size(text) - to)

  defp normalize(text), do: normalize(text, <<>>, [])

  defp normalize(text, chunk, chunks) when byte_size(chunk) > 65_536,
    do: normalize(text, <<>>, [chunk | chunks])

  defp normalize(text, chunk, chunks) do
    case next_line(text) do
      {line, _end, nil} ->
        IO.iodata_to_binary(Enum.reverse(chunks, [chunk, norm_line(line)]))

      {line, _end, rest} ->
        normalize(rest, <<chunk::binary, norm_line(line)::binary, ?\n>>, chunks)
    end
  end

  defp next_line(text) do
    case :binary.match(text, "\n") do
      :nomatch ->
        {text, 0, nil}

      {pos, 1} ->
        <<line::binary-size(^pos), ?\n, rest::binary>> = text

        case line do
          <<body::binary-size(^pos - 1), ?\r>> -> {body, 2, rest}
          _ -> {line, 1, rest}
        end
    end
  end

  defp norm_line(line),
    do: trim_trailing(if ascii?(line), do: line, else: norm_graphemes(line, <<>>))

  defp ascii?(<<a, rest::binary>>) when a < 128, do: ascii?(rest)
  defp ascii?(rest), do: rest == <<>>

  defp norm_graphemes(line, acc) do
    case next_grapheme(line) do
      nil -> acc
      {g, rest} -> norm_graphemes(rest, <<acc::binary, norm(g)::binary>>)
    end
  end

  # Fast-path consecutive ASCII bytes (no CRLF inside a line) to avoid grapheme segmentation.
  defp next_grapheme(<<a, b, _::binary>> = line) when a < 128 and b < 128,
    do: {<<a>>, binary_part(line, 1, byte_size(line) - 1)}

  defp next_grapheme(line), do: String.next_grapheme(line)

  defp norm(<<_ascii>> = g), do: g

  defp norm(g) do
    for <<c::utf8 <- :unicode.characters_to_nfkc_binary(g)>>, into: <<>>, do: plain(c)
  end

  defp plain(c) when c in 0x2018..0x201B, do: "'"
  defp plain(c) when c in 0x201C..0x201F, do: "\""
  defp plain(c) when c in 0x2010..0x2015 or c == 0x2212, do: "-"
  defp plain(c), do: <<c::utf8>>

  defp trim_trailing(s), do: binary_part(s, 0, kept(s, byte_size(s)))

  defp kept(s, n) when n > 0 and binary_part(s, n - 1, 1) in [" ", "\t"], do: kept(s, n - 1)
  defp kept(_s, n), do: n

  # Map normalized byte offset back to original bytes without holding an offset table;
  # `:start` takes the last matching offset and `:end` the first to preserve adjacent trailing whitespace.
  defp offset(text, norm, o, n, target, side) do
    {line, end_size, rest} = next_line(text)

    nl =
      case :binary.match(norm, "\n", scope: {n, byte_size(norm) - n}) do
        {pos, 1} -> pos - n
        :nomatch -> byte_size(norm) - n
      end

    cond do
      target > n + nl ->
        offset(rest, norm, o + byte_size(line) + end_size, n + nl + 1, target, side)

      target == n + nl and side == :start ->
        {:ok, o + byte_size(line)}

      true ->
        boundary(line, target - n, o, 0)
    end
  end

  defp boundary(_line, t, k, t), do: {:ok, k}
  defp boundary(_line, t, _k, nk) when nk > t, do: :error

  defp boundary(line, t, k, nk) do
    {g, rest} = next_grapheme(line)
    boundary(rest, t, k + byte_size(g), nk + byte_size(norm(g)))
  end

  defp check_protected(full, path) do
    with {:error, reason} <- Helyx.ProtectedPath.check(full) do
      {:error, "cannot edit #{path}: #{reason}"}
    end
  end

  defp read(full, path) do
    with {:error, reason} <- Helyx.Text.read_file(full) do
      {:error, "cannot read #{path}: #{reason}"}
    end
  end

  defp write(full, content, path) do
    with {:error, reason} <- File.write(full, content) do
      {:error, "cannot write #{path}: #{:file.format_error(reason)}"}
    end
  end
end
