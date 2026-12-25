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

  @entity ~r/&(#[xX][0-9a-fA-F]{1,8}|#[0-9]{1,9}|[a-zA-Z]{2,6});/
  @spaces ~r/[ \t\r\f]+/u

  @doc "The text of an HTML page."
  @spec to_text(binary()) :: String.t()
  def to_text(html) when is_binary(html) do
    html |> scan([], nil) |> Enum.reverse() |> IO.iodata_to_binary() |> tidy()
  end

  defp scan(<<>>, out, _link), do: out
  defp scan(<<"<!--", rest::binary>>, out, link), do: scan(past(rest, "-->"), out, link)
  defp scan(<<"<", rest::binary>>, out, link), do: tag(rest, out, link)

  defp scan(bin, out, link) do
    {text, rest} =
      case :binary.match(bin, "<") do
        :nomatch -> {bin, <<>>}
        {pos, 1} -> {binary_part(bin, 0, pos), binary_part(bin, pos, byte_size(bin) - pos)}
      end

    scan(rest, [decode(text) | out], note_text(text, link))
  end

  defp tag(<<"/", rest::binary>>, out, link) do
    {name, rest} = tag_name(rest, 0)
    rest = past(rest, ">")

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

  defp tag(<<c, rest::binary>>, out, link) when c in [?!, ??],
    do: scan(past(rest, ">"), out, link)

  defp tag(<<c, _::binary>> = rest, out, link) when c in ?a..?z or c in ?A..?Z do
    {name, rest} = tag_name(rest, 0)
    {href, rest} = read_attrs(rest, nil)
    out = if name in @block, do: ["\n" | out], else: out

    cond do
      name in @skip -> scan(skip(name, rest), out, link)
      name == "a" -> scan(rest, out, anchor(href, link))
      true -> scan(rest, out, link)
    end
  end

  # Treat a stray `<` not followed by a tag name (e.g. `a < b`, `<3`) as literal text.
  defp tag(rest, out, link), do: scan(rest, ["<" | out], note_text("<", link))

  defp anchor(nil, link), do: link
  defp anchor(href, _link), do: %{href: href, text: false}

  defp note_text(_text, nil), do: nil

  defp note_text(text, link),
    do: if(String.trim(text) == "", do: link, else: %{link | text: true})

  defp skip(name, rest) do
    case Regex.run(@closing[name], rest, return: :index) do
      [{pos, _len} | _] -> past(binary_part(rest, pos, byte_size(rest) - pos), ">")
      nil -> <<>>
    end
  end

  defp past(bin, delim) do
    case :binary.match(bin, delim) do
      :nomatch -> <<>>
      {pos, len} -> binary_part(bin, pos + len, byte_size(bin) - pos - len)
    end
  end

  defp tag_name(bin, pos) do
    case bin do
      <<_::binary-size(^pos), c, _::binary>>
      when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c in [?_, ?-, ?:] ->
        tag_name(bin, pos + 1)

      _ ->
        {String.downcase(binary_part(bin, 0, pos)), binary_part(bin, pos, byte_size(bin) - pos)}
    end
  end

  defp read_attrs(<<>>, href), do: {href, <<>>}
  defp read_attrs(<<">", rest::binary>>, href), do: {href, rest}
  defp read_attrs(<<"/", ">", rest::binary>>, href), do: {href, rest}

  defp read_attrs(<<c, rest::binary>>, href) when c in [?\s, ?\t, ?\n, ?\r, ?/],
    do: read_attrs(rest, href)

  defp read_attrs(rest, href) do
    {attr, rest} = attr_name(rest, 0)

    case skip_space(rest) do
      <<"=", rest::binary>> ->
        {value, rest} = rest |> skip_space() |> attr_value()
        read_attrs(rest, if(attr == "href", do: value, else: href))

      rest ->
        read_attrs(rest, href)
    end
  end

  defp attr_name(bin, pos) do
    case bin do
      <<_::binary-size(^pos), c, _::binary>>
      when c not in [?\s, ?\t, ?\n, ?\r, ?=, ?/, ?>] ->
        attr_name(bin, pos + 1)

      _ ->
        {String.downcase(binary_part(bin, 0, pos)), binary_part(bin, pos, byte_size(bin) - pos)}
    end
  end

  defp skip_space(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: skip_space(rest)
  defp skip_space(rest), do: rest

  defp attr_value(<<quote, rest::binary>>) when quote in [?", ?'] do
    case :binary.match(rest, <<quote>>) do
      :nomatch ->
        {rest, <<>>}

      {pos, 1} ->
        {binary_part(rest, 0, pos), binary_part(rest, pos + 1, byte_size(rest) - pos - 1)}
    end
  end

  defp attr_value(rest) do
    case :binary.match(rest, [">", " ", "\t", "\n", "\r"]) do
      :nomatch -> {rest, <<>>}
      {pos, _len} -> {binary_part(rest, 0, pos), binary_part(rest, pos, byte_size(rest) - pos)}
    end
  end

  defp decode(text) do
    if :binary.match(text, "&") == :nomatch,
      do: text,
      else: Regex.replace(@entity, text, fn whole, name -> entity_char(name) || whole end)
  end

  defp entity_char("#x" <> hex), do: code(hex, 16)
  defp entity_char("#X" <> hex), do: code(hex, 16)
  defp entity_char("#" <> decimal), do: code(decimal, 10)
  defp entity_char(name), do: Map.get(@named, name)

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
    |> Enum.map_join("\n", &(&1 |> String.replace(@spaces, " ") |> String.trim()))
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.trim("\n")
  end
end
