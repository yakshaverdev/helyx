defmodule Helyx.UIBlocksTest do
  # Constructors build blocks that pass `Helyx.UIBlock.check/1` unchanged
  # with their fallback text (`docs/features/ui-blocks.md`).
  use ExUnit.Case, async: true

  alias Helyx.UIBlocks

  test "constructors build valid UI blocks with fallback text and omit nil fields" do
    steps = [
      %{"title" => "Read", "status" => "done"},
      %{"title" => "Write", "status" => "pending"}
    ]

    txt = "# Ship it (approved)\n\nDo **this**.\n\n- [done] Read\n- [pending] Write"
    plan = UIBlocks.plan("Ship it", body: "Do **this**.", status: "approved", steps: steps)
    p_fields = [title: "Ship it", status: "approved", body: "Do **this**.", steps: steps]
    ok(plan, [kind: "plan", text: txt] ++ p_fields)

    bare = UIBlocks.plan("Bare")
    ok(bare, kind: "plan", text: "# Bare (draft)", title: "Bare", status: "draft", body: "")

    src = "graph TD; A-->B"
    m = UIBlocks.diagram("mermaid", src, title: "Flow")
    m_txt = "```mermaid\n#{src}\n```"
    ok(m, kind: "diagram", text: m_txt, format: "mermaid", source: src, title: "Flow")

    dot = UIBlocks.diagram("dot", "digraph {}")
    ok(dot, kind: "diagram", text: "```dot\ndigraph {}\n```", format: "dot", source: "digraph {}")

    path = "/tmp/a.png"
    img = UIBlocks.media("image/png", path: path, alt: "A chart", width: 640, height: 480)
    img_f = [mime: "image/png", path: path, alt: "A chart", width: 640, height: 480]
    ok(img, [kind: "media", text: "[media: A chart] #{path}"] ++ img_f)

    url = "https://example.com/v.mp4"
    vid = UIBlocks.media("video/mp4", url: url)
    ok(vid, kind: "media", text: "[media: video/mp4] #{url}", mime: "video/mp4", url: url)

    sec1 = UIBlocks.secret("Token")
    ok(sec1, kind: "secret", text: "secret: Token", label: "Token", delivery: "file")

    sec2 = UIBlocks.secret("Token", hint: "h", delivery: "env")
    ok(sec2, kind: "secret", text: "secret: Token", label: "Token", hint: "h", delivery: "env")

    html = UIBlocks.html("Chart", "<p>hi</p>")
    ok(html, kind: "html", text: "[html: Chart]", title: "Chart", html: "<p>hi</p>", height: 360)
  end

  test "html/3 clamps height and oversized plan/html blocks are cut to their text" do
    for {input, expected} <- [{50, 120}, {480, 480}, {5000, 1200}] do
      assert UIBlocks.html("T", "x", height: input)["height"] == expected, "height #{input}"
    end

    big_plan = UIBlocks.plan("Big", body: String.duplicate("x", 70_000))
    assert {:ok, %{"kind" => "plan", "cut" => true} = cut} = Helyx.UIBlock.check(big_plan)
    assert Enum.sort(Map.keys(cut)) == ["cut", "kind", "text"]

    big_html = UIBlocks.html("Big", String.duplicate("x", 70_000))

    assert {:ok, %{"kind" => "html", "text" => "[html: Big]", "cut" => true}} =
             Helyx.UIBlock.check(big_html)
  end

  defp ok(block, fields) do
    expected = Map.new(fields, fn {k, v} -> {Atom.to_string(k), v} end)
    assert Helyx.UIBlock.check(block) == {:ok, block}, "#{expected["kind"]}: check"
    assert block == expected, "#{expected["kind"]}: #{expected["text"]}"
  end
end
