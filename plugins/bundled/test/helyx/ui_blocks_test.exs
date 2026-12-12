defmodule Helyx.UIBlocksTest do
  # The constructors of the plan, diagram, media, and secret blocks build
  # blocks that pass `Helyx.UIBlock.check/1` unchanged, with their fallback
  # text (docs/features/ui-blocks.md).
  use ExUnit.Case, async: true

  alias Helyx.UIBlocks

  defp checked(block) do
    assert {:ok, ^block} = Helyx.UIBlock.check(block)
    block
  end

  test "plan" do
    steps = [
      %{"title" => "Read", "status" => "done"},
      %{"title" => "Write", "status" => "pending"}
    ]

    block =
      checked(UIBlocks.plan("Ship it", body: "Do **this**.", status: "approved", steps: steps))

    assert block == %{
             "kind" => "plan",
             "text" => "# Ship it (approved)\n\nDo **this**.\n\n- [done] Read\n- [pending] Write",
             "title" => "Ship it",
             "status" => "approved",
             "body" => "Do **this**.",
             "steps" => steps
           }

    assert checked(UIBlocks.plan("Bare")) == %{
             "kind" => "plan",
             "text" => "# Bare (draft)",
             "title" => "Bare",
             "status" => "draft",
             "body" => ""
           }
  end

  test "a plan over the bound is cut to its text" do
    block = UIBlocks.plan("Big", body: String.duplicate("x", 70_000))
    assert {:ok, %{"kind" => "plan", "cut" => true} = cut} = Helyx.UIBlock.check(block)
    assert Map.keys(cut) |> Enum.sort() == ["cut", "kind", "text"]
  end

  test "diagram" do
    assert checked(UIBlocks.diagram("mermaid", "graph TD; A-->B", title: "Flow")) == %{
             "kind" => "diagram",
             "text" => "```mermaid\ngraph TD; A-->B\n```",
             "format" => "mermaid",
             "source" => "graph TD; A-->B",
             "title" => "Flow"
           }

    refute Map.has_key?(checked(UIBlocks.diagram("dot", "digraph {}")), "title")
  end

  test "media" do
    assert checked(
             UIBlocks.media("image/png",
               path: "/tmp/a.png",
               alt: "A chart",
               width: 640,
               height: 480
             )
           ) ==
             %{
               "kind" => "media",
               "text" => "[media: A chart] /tmp/a.png",
               "mime" => "image/png",
               "path" => "/tmp/a.png",
               "alt" => "A chart",
               "width" => 640,
               "height" => 480
             }

    assert checked(UIBlocks.media("video/mp4", url: "https://example.com/v.mp4"))["text"] ==
             "[media: video/mp4] https://example.com/v.mp4"
  end

  test "secret" do
    assert checked(UIBlocks.secret("Token")) == %{
             "kind" => "secret",
             "text" => "secret: Token",
             "label" => "Token",
             "delivery" => "file"
           }

    assert checked(UIBlocks.secret("Token", hint: "h", delivery: "env")) == %{
             "kind" => "secret",
             "text" => "secret: Token",
             "label" => "Token",
             "hint" => "h",
             "delivery" => "env"
           }
  end

  test "html" do
    assert checked(UIBlocks.html("Chart", "<p>hi</p>")) == %{
             "kind" => "html",
             "text" => "[html: Chart]",
             "title" => "Chart",
             "html" => "<p>hi</p>",
             "height" => 360
           }

    assert UIBlocks.html("T", "x", height: 50)["height"] == 120
    assert UIBlocks.html("T", "x", height: 5000)["height"] == 1200
    assert UIBlocks.html("T", "x", height: 480)["height"] == 480
  end

  test "an html block over the bound is cut to its text" do
    block = UIBlocks.html("Big", String.duplicate("x", 70_000))

    assert {:ok, %{"kind" => "html", "text" => "[html: Big]", "cut" => true}} =
             Helyx.UIBlock.check(block)
  end
end
