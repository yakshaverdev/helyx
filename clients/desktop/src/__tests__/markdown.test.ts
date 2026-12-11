import { describe, expect, it } from "vitest";
import { isFilePath, parseInline, parseMarkdown, pathOf } from "../lib/markdown";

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

describe("tables and paths", () => {
  it("reads a table with its head and its rows", () => {
    const [intro, table] = parseMarkdown("The bounds:\n\n| Bound | Value |\n|---|---|\n| Events held | 2,048 |\n| On overflow | `snapshot` |\n\nAfter.");
    expect(intro.type).toBe("paragraph");
    expect(table).toEqual({
      type: "table",
      head: [[{ type: "text", text: "Bound" }], [{ type: "text", text: "Value" }]],
      rows: [
        [[{ type: "text", text: "Events held" }], [{ type: "text", text: "2,048" }]],
        [[{ type: "text", text: "On overflow" }], [{ type: "code", text: "snapshot" }]],
      ],
    });
  });

  it("reads a table that follows a paragraph with no empty line", () => {
    const blocks = parseMarkdown("The bounds:\n| A | B |\n|---|---|\n| 1 | 2 |");
    expect(blocks.map((b) => b.type)).toEqual(["paragraph", "table"]);
  });

  it("keeps a line with a bar as prose when no rule line follows", () => {
    expect(parseMarkdown("a | b\nc").map((b) => b.type)).toEqual(["paragraph"]);
  });

  it("knows inline code that names a file", () => {
    for (const path of ["lib/helyx/session.ex", "clients/desktop/src/shell/regions.ts", "session.ex:21", "README.md", "src/App.tsx:10-24", "bin/helyx"]) {
      expect(isFilePath(path), path).toBe(path !== "bin/helyx");
    }
    for (const code of ["Checkpoint.restore/2", "claim_code/2", "{:error, :turn_open}", "mix test", "Stage view", "GenServer.call", "1.2.3", ":conversation"]) {
      expect(isFilePath(code), code).toBe(false);
    }
  });

  it("drops the line part of a file reference", () => {
    expect(pathOf("lib/helyx/session.ex:21-40")).toBe("lib/helyx/session.ex");
    expect(pathOf("README.md")).toBe("README.md");
  });
});
