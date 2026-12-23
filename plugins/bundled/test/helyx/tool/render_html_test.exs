defmodule Helyx.Tool.RenderHTMLTest do
  # The render_html tool: inline HTML or an .html file becomes one `html` UI block
  # within the size and JSON-encoded block bounds (docs/features/ui-blocks.md).
  use ExUnit.Case, async: true

  alias Helyx.Tool.RenderHTML

  @moduletag :tmp_dir

  defp html(extra), do: Map.merge(%{"title" => "T", "html" => "x"}, extra)

  test "renders inline HTML and .html files within bounds", %{tmp_dir: dir} do
    chart = %{"title" => "Chart", "html" => "<p>hi</p>", "height" => 500}
    assert {:ok, "Rendered HTML visual: Chart", [block]} = RenderHTML.run(chart, dir)
    assert block == Map.merge(chart, %{"kind" => "html", "text" => "[html: Chart]"})
    assert {:ok, ^block} = Helyx.UIBlock.check(block)

    for {extra, h} <- [{%{}, 360}, {%{"height" => 120}, 120}, {%{"height" => 1200}, 1200}] do
      assert {:ok, _text, [%{"height" => ^h}]} = RenderHTML.run(html(extra), dir)
    end

    assert {:ok, _, _} = RenderHTML.run(html(%{"title" => String.duplicate("t", 200)}), dir)

    most = String.duplicate("x", RenderHTML.max_html_bytes())
    assert {:ok, _text, [max_block]} = RenderHTML.run(html(%{"html" => most}), dir)
    assert {:ok, ^max_block} = Helyx.UIBlock.check(max_block)

    File.write!(Path.join(dir, "chart.html"), "<svg></svg>")

    for {path, cwd} <- [{"chart.html", dir}, {Path.join(dir, "chart.html"), "/"}] do
      assert {:ok, _text, [%{"html" => "<svg></svg>"}]} =
               RenderHTML.run(%{"title" => "T", "path" => path}, cwd)
    end
  end

  test "rejects invalid arguments, size/encoding bounds, and bad file paths", %{tmp_dir: dir} do
    max = RenderHTML.max_html_bytes()
    File.write!(Path.join(dir, "notes.txt"), "x")
    File.write!(Path.join(dir, "big.html"), String.duplicate("x", max + 1))

    assert {:error, "give one of html or path"} = RenderHTML.run(%{"title" => "T"}, dir)

    assert {:error, "give one of html or path, not both"} =
             RenderHTML.run(html(%{"path" => "a.html"}), dir)

    # JSON-escaped quotes push raw max_html_bytes() past the UI block bound; never cut.
    for {args, expected} <- [
          {%{"title" => "T", "path" => "notes.txt"}, "must be an .html file"},
          {%{"title" => "T", "path" => "gone.html"}, "cannot read gone.html"},
          {%{"title" => "T", "path" => "big.html"}, "the most is #{max}"},
          {html(%{"html" => String.duplicate("\"", max)}), "over the bound of a UI block"}
        ] do
      assert {:error, msg} = RenderHTML.run(args, dir)
      assert msg =~ expected
    end

    for extra <- [
          %{"html" => String.duplicate("x", max + 1)},
          %{"height" => 119},
          %{"height" => 1201},
          %{"title" => ""},
          %{"title" => String.duplicate("t", 201)}
        ] do
      assert {:error, _} = RenderHTML.run(html(extra), dir)
    end
  end
end
