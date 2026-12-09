import { describe, expect, it } from "vitest";
import { parseInline, parseMarkdown } from "../lib/markdown";

describe("parseMarkdown", () => {
  it("reads headings, paragraphs, and rules", () => {
    expect(parseMarkdown("## Plan\n\nFirst line\nsecond line\n\n---")).toEqual([
      { type: "heading", level: 2, children: [{ type: "text", text: "Plan" }] },
      { type: "paragraph", children: [{ type: "text", text: "First line second line" }] },
      { type: "rule" },
    ]);
  });

  it("reads ordered and bullet lists with their start", () => {
    const [ordered, bullets] = parseMarkdown("3. three\n4. four\n\n- a\n- b");
    expect(ordered).toMatchObject({ type: "list", ordered: true, start: 3 });
    expect(ordered.type === "list" && ordered.items).toHaveLength(2);
    expect(bullets).toMatchObject({ type: "list", ordered: false, items: [[{ text: "a" }], [{ text: "b" }]] });
  });

  it("keeps fenced code verbatim with its language", () => {
    expect(parseMarkdown("```ts\nconst a = **1**;\n\n# not a heading\n```")).toEqual([
      { type: "code", lang: "ts", text: "const a = **1**;\n\n# not a heading" },
    ]);
  });

  it("reads an unclosed fence while a reply streams", () => {
    expect(parseMarkdown("text\n```py\nprint(1)")).toEqual([
      { type: "paragraph", children: [{ type: "text", text: "text" }] },
      { type: "code", lang: "py", text: "print(1)" },
    ]);
  });

  it("reads block quotes", () => {
    expect(parseMarkdown("> quoted\n> more")).toEqual([{ type: "quote", children: [{ type: "text", text: "quoted more" }] }]);
  });
});

describe("parseInline", () => {
  it("reads code, bold, italic, and links", () => {
    expect(parseInline("Run `mix test` **now** or _later_, see [docs](https://helyx.dev)")).toEqual([
      { type: "text", text: "Run " },
      { type: "code", text: "mix test" },
      { type: "text", text: " " },
      { type: "strong", children: [{ type: "text", text: "now" }] },
      { type: "text", text: " or " },
      { type: "em", children: [{ type: "text", text: "later" }] },
      { type: "text", text: ", see " },
      { type: "link", href: "https://helyx.dev", children: [{ type: "text", text: "docs" }] },
    ]);
  });

  it("drops unsafe link schemes and keeps their text", () => {
    const nodes = parseInline("[click](javascript:alert(1))");
    expect(nodes.some((n) => n.type === "link")).toBe(false);
    expect(nodes[0]).toEqual({ type: "text", text: "click" });
  });

  it("leaves snake_case words alone", () => {
    expect(parseInline("call permission_mode_for now")).toEqual([{ type: "text", text: "call permission_mode_for now" }]);
  });

  it("does not read markup inside inline code", () => {
    expect(parseInline("`**x**`")).toEqual([{ type: "code", text: "**x**" }]);
  });
});
