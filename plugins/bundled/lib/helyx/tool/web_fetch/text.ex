defmodule Helyx.Tool.WebFetch.Text do
  @moduledoc false
  # Single-pass HTML-to-text scanner for `Helyx.Tool.WebFetch`.

  # Exclude `head` because omitting `</head>` is common and would swallow the body.
  @skip ~w(noscript script style svg)

  @closing for name <- @skip,
               into: %{},
               do: {name, Regex.compile!("</\\s*" <> name <> "\\b", "i")}

  @block ~w(address article aside blockquote br dd details div dl dt fieldset
            figcaption figure footer form h1 h2 h3 h4 h5 h6 header hr li main nav ol
            p pre section summary table tbody td tfoot th thead title tr ul)

  @named %{
    "amp" => "&",
    "apos" => "'",
    "gt" => ">",
    "lt" => "<",
    "nbsp" => " ",
    "quot" => "\""
  }

  @entity_bytes 10

  @spaces ~r/[ \t\r\f\v]+/

  @doc "The text of an HTML page."
  @spec to_text(binary()) :: String.t()
  def to_text(html) when is_binary(html) do
    html |> scan([], nil) |> Enum.reverse() |> IO.iodata_to_binary() |> tidy()
  end

  defp scan(<<>>, out, _link), do: out

  defp scan(<<"<!--", rest::binary>>, out, link), do: scan(comment(rest), out, link)
  defp scan(<<"<", rest::binary>>, out, link), do: tag(rest, out, link)

  defp scan(bin, out, link) do
    {text, rest} = span(bin)
    scan(rest, [decode(text) | out], note_text(text, link))
  end

  defp span(bin) do
    case :binary.match(bin, "<") do
      :nomatch -> {bin, <<>>}
      {pos, 1} -> {binary_part(bin, 0, pos), binary_part(bin, pos, byte_size(bin) - pos)}
    end
  end

  defp comment(rest) do
    case :binary.match(rest, "-->") do
      :nomatch -> <<>>
      {pos, 3} -> binary_part(rest, pos + 3, byte_size(rest) - pos - 3)
    end
  end

  defp tag(<<"/", rest::binary>>, out, link), do: close(rest, out, link)
  defp tag(<<"!", rest::binary>>, out, link), do: scan(past_gt(rest), out, link)
  defp tag(<<"?", rest::binary>>, out, link), do: scan(past_gt(rest), out, link)

  defp tag(rest, out, link) do
    {name, rest} = name(rest)
    {href, rest} = attributes(rest, nil)

    cond do
      name in @skip -> scan(skip(name, rest), out, link)
      name == "a" -> scan(rest, new_line(out, name), anchor(href, link))
      true -> scan(rest, new_line(out, name), link)
    end
  end

  defp anchor(nil, link), do: link
  defp anchor(href, _link), do: %{href: href, text: false}

  defp close(rest, out, link) do
    {name, rest} = name(rest)
    rest = past_gt(rest)

    cond do
      name == "a" and link != nil ->
        out = if link.text, do: [[" (", decode(link.href), ")"] | out], else: out
        scan(rest, out, nil)

      name in @block ->
        scan(rest, ["\n" | out], link)

      true ->
        scan(rest, out, link)
    end
  end

  defp new_line(out, name) when name in @block, do: ["\n" | out]
  defp new_line(out, _name), do: out

  defp note_text(_text, nil), do: nil

  defp note_text(text, link),
    do: if(String.trim(text) == "", do: link, else: %{link | text: true})

  defp skip(name, rest) do
    case Regex.run(@closing[name], rest, return: :index) do
      [{pos, _length} | _] -> past_gt(binary_part(rest, pos, byte_size(rest) - pos))
      nil -> <<>>
    end
  end

  defp past_gt(bin) do
    case :binary.match(bin, ">") do
      :nomatch -> <<>>
      {pos, 1} -> binary_part(bin, pos + 1, byte_size(bin) - pos - 1)
    end
  end

  defp name(rest), do: name(rest, [])

  defp name(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ?-, ?:],
       do: name(rest, [acc, <<c>>])

  defp name(rest, acc), do: {String.downcase(IO.iodata_to_binary(acc)), rest}

  defp attributes(<<>>, href), do: {href, <<>>}
  defp attributes(<<">", rest::binary>>, href), do: {href, rest}
  defp attributes(<<"/", ">", rest::binary>>, href), do: {href, rest}

  defp attributes(<<c, rest::binary>>, href) when c in [?\s, ?\t, ?\n, ?\r],
    do: attributes(rest, href)

  defp attributes(rest, href) do
    {name, rest} = attribute_name(rest, [])

    case skip_space(rest) do
      <<"=", rest::binary>> ->
        {value, rest} = rest |> skip_space() |> attribute_value()
        attributes(rest, if(name == "href", do: value, else: href))

      rest ->
        attributes(rest, href)
    end
  end

  defp attribute_name(<<c, rest::binary>>, acc) when c in [?\s, ?\t, ?\n, ?\r, ?=, ?/, ?>],
    do: {IO.iodata_to_binary(acc), <<c, rest::binary>>}

  defp attribute_name(<<c, rest::binary>>, acc), do: attribute_name(rest, [acc, <<c>>])
  defp attribute_name(<<>>, acc), do: {IO.iodata_to_binary(acc), <<>>}

  defp skip_space(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: skip_space(rest)
  defp skip_space(rest), do: rest

  defp attribute_value(<<quote, rest::binary>>) when quote in [?", ?'] do
    case :binary.match(rest, <<quote>>) do
      :nomatch ->
        {rest, <<>>}

      {pos, 1} ->
        {binary_part(rest, 0, pos), binary_part(rest, pos + 1, byte_size(rest) - pos - 1)}
    end
  end

  defp attribute_value(rest) do
    case :binary.match(rest, [">", " ", "\t", "\n", "\r"]) do
      :nomatch -> {rest, <<>>}
      {pos, _length} -> {binary_part(rest, 0, pos), binary_part(rest, pos, byte_size(rest) - pos)}
    end
  end

  defp decode(text) do
    if :binary.match(text, "&") == :nomatch, do: text, else: decode(text, [])
  end

  defp decode(<<>>, acc), do: Enum.reverse(acc)

  defp decode(text, acc) do
    case :binary.match(text, "&") do
      :nomatch ->
        Enum.reverse([text | acc])

      {pos, 1} ->
        prefix = binary_part(text, 0, pos)
        rest = binary_part(text, pos, byte_size(text) - pos)
        {value, rest} = entity(rest)
        decode(rest, [value, prefix | acc])
    end
  end

  defp entity(<<"&", rest::binary>>) do
    case :binary.match(rest, ";", scope: {0, min(byte_size(rest), @entity_bytes)}) do
      :nomatch ->
        {"&", rest}

      {pos, 1} ->
        name = binary_part(rest, 0, pos)
        after_semi = binary_part(rest, pos + 1, byte_size(rest) - pos - 1)

        case char(name) do
          nil -> {"&" <> name <> ";", after_semi}
          char -> {char, after_semi}
        end
    end
  end

  defp char("#x" <> hex), do: code(hex, 16)
  defp char("#X" <> hex), do: code(hex, 16)
  defp char("#" <> decimal), do: code(decimal, 10)
  defp char(name), do: Map.get(@named, name)

  defp code(digits, base) do
    case Integer.parse(digits, base) do
      {code, ""} when code > 0 and code <= 0x10FFFF and code not in 0xD800..0xDFFF ->
        <<code::utf8>>

      _other ->
        nil
    end
  end

  defp tidy(text) do
    text
    |> String.split("\n")
    |> Enum.map(&line/1)
    |> collapse([], true)
    |> Enum.drop_while(&(&1 == ""))
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  defp line(line), do: line |> String.replace(@spaces, " ") |> String.trim()

  defp collapse([], acc, _blank?), do: acc
  defp collapse(["" | rest], acc, true), do: collapse(rest, acc, true)
  defp collapse(["" | rest], acc, false), do: collapse(rest, ["" | acc], true)
  defp collapse([line | rest], acc, _blank?), do: collapse(rest, [line | acc], false)
end
