defmodule Helyx.Tool.WebFetch.TextTest do
  # HTML-to-text scanner boundary: skipped elements, block/line normalization,
  # entities, links, and attribute quoting (`Helyx.Tool.WebFetch.Text`).
  use ExUnit.Case, async: true

  alias Helyx.Tool.WebFetch.Text

  test "strips ignored elements and normalizes tags, blocks, and whitespace" do
    skipped =
      "<html><head><style>p { color: red }</style></head><body><script>alert(\"x\")</script>" <>
        "<noscript>no js</noscript><svg><text>vector</text></svg>" <>
        "<!-- hidden <p>p</p> --><p>shown</p></body></html>"

    cases = [
      {skipped, "shown"},
      # Unclosed <head> must not swallow <body>; <title> stays as a line.
      {"<html><head><title>Docs</title><meta charset=utf-8><body><p>shown</p>", "Docs\n\nshown"},
      # Skipped tag ends only at its own closing tag, not inner close tags.
      {"<script>if (a < b) {}</div><p>x</p></script><p>after</p>", "after"},
      {"<div>a</div><div>b</div>", "a\n\nb"},
      {"a<br>b", "a\nb"},
      {"<ul><li>one</li><li>two</li></ul>", "one\n\ntwo"},
      {"<div><p>a <b>bold</b> and <i>it</i></p></div>", "a bold and it"},
      {"<div><p>a", "a"},
      {"<p>a<p>b", "a\nb"},
      {"<p>a</p>\n\n\n<p></p>\n\n<p>b</p>", "a\n\nb"},
      {"\n\n<p>a</p>\n\n", "a"},
      {"<p>  a\t\tb \r\n c  </p>", "a b\nc"},
      {"<p>a   b</p>", "a b"},
      {"<P>A</P><SCRIPT>x</SCRIPT><P>B</P>", "A\n\nB"},
      {"<!DOCTYPE html><p>a</p>", "a"},
      {"<p>a<img src=x /><input value=1>b</p>", "ab"},
      {"I <3 don't <p>next</p> end", "I <3 don't\nnext\nend"},
      {"<p don't>one</p><p>two isn't</p>three", "one\n\ntwo isn't\nthree"},
      {"<p>хорошо и Ångström</p>", "хорошо и Ångström"},
      {"plain text", "plain text"},
      {"", ""}
    ]

    for {html, expected} <- cases do
      assert Text.to_text(html) == expected, inspect(html)
    end
  end

  test "decodes entities and formats links across attribute quoting styles" do
    cases = [
      {"<p>&amp; &lt; &gt; &quot; &#39; &nbsp;x</p>", ~s|& < > " ' x|},
      {"<p>&#65;&#x42;&#X1F600;&#000000065;</p>", "AB😀A"},
      # Unknown, surrogate, zero, and out-of-range codepoints remain literal.
      {"<p>&unknown; &#xD800; &#0; &#x110000;</p>", "&unknown; &#xD800; &#0; &#x110000;"},
      {"<p>See <a href=\"/d?a=1&amp;b=2\">the docs</a>.</p>", "See the docs (/d?a=1&b=2)."},
      {"<p><a href=\"http://e.com\">e</a></p>", "e (http://e.com)"},
      {"<p><a href=\"/x\"></a>none</p>", "none"},
      {"<p><a>bare</a> and <a href=\"/y\">y</a></p>", "bare and y (/y)"},
      {"<a href='/a'>s</a>", "s (/a)"},
      {"<a href=/b>s</a>", "s (/b)"},
      {"<a href=/search?q=elixir&p=1>s</a>", "s (/search?q=elixir&p=1)"},
      {"<a href=/it's>x</a><p>one</p>", "x (/it's)\none"},
      {~s|<a title="See href=example" href="/docs">Docs</a>|, "Docs (/docs)"},
      {~s|<a class="x"href="/b">x</a>|, "x (/b)"},
      {"<a/href=/x>y</a>", "y (/x)"},
      {~s|<a class="x" href="/c" id=y>s</a>|, "s (/c)"}
    ]

    for {html, expected} <- cases do
      assert Text.to_text(html) == expected, inspect(html)
    end
  end
end
