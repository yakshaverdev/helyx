defmodule Helyx.Tool.RenderHTMLTest do
  # The render_html tool: inline HTML or an .html file becomes one `html`
  # UI block within the bound; the checks of the arguments at their bounds.
  use ExUnit.Case, async: true

  alias Helyx.Tool.RenderHTML

  @moduletag :tmp_dir

  test "inline html gives its text and its block", %{tmp_dir: dir} do
    assert {:ok, "Rendered HTML visual: Chart", [block]} =
             RenderHTML.run(%{"title" => "Chart", "html" => "<p>hi</p>", "height" => 500}, dir)

    assert block == %{
             "kind" => "html",
             "text" => "[html: Chart]",
             "title" => "Chart",
             "html" => "<p>hi</p>",
             "height" => 500
           }

    assert {:ok, ^block} = Helyx.UIBlock.check(block)
  end

  test "the height defaults to 360, and 120 and 1200 pass while 119 and 1201 fail", %{
    tmp_dir: dir
  } do
    run = fn extra -> RenderHTML.run(Map.merge(%{"title" => "T", "html" => "x"}, extra), dir) end
    assert {:ok, _text, [%{"height" => 360}]} = run.(%{})
    assert {:ok, _text, [%{"height" => 120}]} = run.(%{"height" => 120})
    assert {:ok, _text, [%{"height" => 1200}]} = run.(%{"height" => 1200})
    assert {:error, _} = run.(%{"height" => 119})
    assert {:error, _} = run.(%{"height" => 1201})
  end

  test "an .html file relative to the working directory", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "chart.html"), "<svg></svg>")

    assert {:ok, _text, [%{"html" => "<svg></svg>"}]} =
             RenderHTML.run(%{"title" => "T", "path" => "chart.html"}, dir)

    assert {:ok, _text, [%{"html" => "<svg></svg>"}]} =
             RenderHTML.run(%{"title" => "T", "path" => Path.join(dir, "chart.html")}, "/")
  end

  test "exactly one of html and path", %{tmp_dir: dir} do
    assert {:error, "give one of html or path"} = RenderHTML.run(%{"title" => "T"}, dir)

    assert {:error, "give one of html or path, not both"} =
             RenderHTML.run(%{"title" => "T", "html" => "x", "path" => "a.html"}, dir)
  end

  test "a path that is not an .html file, is missing, or is too big fails", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "notes.txt"), "x")
    assert {:error, msg} = RenderHTML.run(%{"title" => "T", "path" => "notes.txt"}, dir)
    assert msg =~ "must be an .html file"

    assert {:error, msg} = RenderHTML.run(%{"title" => "T", "path" => "gone.html"}, dir)
    assert msg =~ "cannot read gone.html"

    File.write!(
      Path.join(dir, "big.html"),
      String.duplicate("x", RenderHTML.max_html_bytes() + 1)
    )

    assert {:error, msg} = RenderHTML.run(%{"title" => "T", "path" => "big.html"}, dir)
    assert msg =~ "the most is #{RenderHTML.max_html_bytes()}"
  end

  test "html of max_html_bytes() passes within the block bound, one byte more fails", %{
    tmp_dir: dir
  } do
    most = String.duplicate("x", RenderHTML.max_html_bytes())
    assert {:ok, _text, [block]} = RenderHTML.run(%{"title" => "T", "html" => most}, dir)
    assert {:ok, ^block} = Helyx.UIBlock.check(block)

    assert {:error, _} = RenderHTML.run(%{"title" => "T", "html" => most <> "x"}, dir)
  end

  test "html whose escapes push the block over the bound fails, never cut", %{tmp_dir: dir} do
    quotes = String.duplicate("\"", RenderHTML.max_html_bytes())
    assert {:error, msg} = RenderHTML.run(%{"title" => "T", "html" => quotes}, dir)
    assert msg =~ "over the bound of a UI block"
  end

  test "the title is 1 to 200 bytes", %{tmp_dir: dir} do
    assert {:ok, _, _} =
             RenderHTML.run(%{"title" => String.duplicate("t", 200), "html" => "x"}, dir)

    assert {:error, _} =
             RenderHTML.run(%{"title" => String.duplicate("t", 201), "html" => "x"}, dir)

    assert {:error, _} = RenderHTML.run(%{"title" => "", "html" => "x"}, dir)
  end
end
