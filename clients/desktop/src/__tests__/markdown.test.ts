import { describe, expect, it } from "vitest";
import { isFilePath, parseInline, parseMarkdown, pathOf } from "../lib/markdown";

describe("parseMarkdown", () => {
  it("reads headings, paragraphs, rules, fences (closed and streaming), and block quotes", () => {
    const cases: [string, string, ReturnType<typeof parseMarkdown>][] = [
      ["headings/paragraphs/rules", "## Plan\n\nFirst line\nsecond line\n\n---", [
        { type: "heading", level: 2, children: [{ type: "text", text: "Plan" }] },
        { type: "paragraph", children: [{ type: "text", text: "First line second line" }] },
        { type: "rule" },
      ]],
      ["fenced code verbatim", "```ts\nconst a = **1**;\n\n# not a heading\n```", [
        { type: "code", lang: "ts", text: "const a = **1**;\n\n# not a heading" },
      ]],
      ["unclosed streaming fence", "text\n```py\nprint(1)", [
        { type: "paragraph", children: [{ type: "text", text: "text" }] },
        { type: "code", lang: "py", text: "print(1)" },
      ]],
      ["block quotes", "> quoted\n> more", [{ type: "quote", children: [{ type: "text", text: "quoted more" }] }]],
    ];
    for (const [label, input, want] of cases) expect(parseMarkdown(input), label).toEqual(want);
  });

  it("reads ordered and bullet lists with their start", () => {
    const [ordered, bullets] = parseMarkdown("3. three\n4. four\n\n- a\n- b");
    expect(ordered).toMatchObject({ type: "list", ordered: true, start: 3 });
    expect(ordered.type === "list" && ordered.items).toHaveLength(2);
    expect(bullets).toMatchObject({ type: "list", ordered: false, items: [[{ text: "a" }], [{ text: "b" }]] });
  });
});

describe("parseInline", () => {
  it("parses formatting and safe links, strips unsafe javascript: links, and leaves snake_case/code verbatim", () => {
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

    const unsafe = parseInline("[click](javascript:alert(1))");
    expect(unsafe.some((n) => n.type === "link"), "javascript: scheme stripped").toBe(false);
    expect(unsafe[0], "javascript: link text kept").toEqual({ type: "text", text: "click" });

    expect(parseInline("call permission_mode_for now"), "snake_case").toEqual([{ type: "text", text: "call permission_mode_for now" }]);
    expect(parseInline("`**x**`"), "markup inside code").toEqual([{ type: "code", text: "**x**" }]);
  });
});

describe("tables and paths", () => {
  it("parses tables with or without blank lines and keeps non-table bars as prose", () => {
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
    expect(parseMarkdown("The bounds:\n| A | B |\n|---|---|\n| 1 | 2 |").map((b) => b.type), "tight table").toEqual(["paragraph", "table"]);
    expect(parseMarkdown("a | b\nc").map((b) => b.type), "prose bar").toEqual(["paragraph"]);
  });

  it("distinguishes file paths from code snippets and strips line ranges", () => {
    for (const path of ["lib/helyx/session.ex", "clients/desktop/src/shell/regions.ts", "session.ex:21", "README.md", "src/App.tsx:10-24", "bin/helyx"]) {
      expect(isFilePath(path), path).toBe(path !== "bin/helyx");
    }
    for (const code of ["Checkpoint.restore/2", "claim_code/2", "{:error, :turn_open}", "mix test", "Stage view", "GenServer.call", "1.2.3", ":conversation"]) {
      expect(isFilePath(code), code).toBe(false);
    }
    expect(pathOf("lib/helyx/session.ex:21-40")).toBe("lib/helyx/session.ex");
    expect(pathOf("README.md")).toBe("README.md");
  });
});
