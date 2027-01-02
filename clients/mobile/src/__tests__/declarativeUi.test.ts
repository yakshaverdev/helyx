// Mobile declarative `Helyx.UI` catalog sync, discovery controller, composition,
// shared form/list/tree/action helpers, and native per-tab `detail_screen` navigation tests.

import fs from "node:fs";
import path from "node:path";
import { describe, expect, it, vi } from "vitest";
import { InvokeError } from "../../../shared/invoke";
import {
  buildFormSubmitParams,
  computeChartGeometry,
  computeProgressPercent,
  countSiblingIds,
  createDeclarativeFormController,
  createDeclarativeScreenController,
  filterListItems,
  findListByKey,
  findSheetByKey,
  formatChartTooltipValue,
  formatTableCell,
  initialFormValues,
  isDefiniteServerError,
  isSafeExternalUrl,
  listKeyOf,
  nodePathSegment,
  parseUiActionOutcome,
  parseUiChatBlock,
  parseUiRenderReply,
  parseUiScreensReply,
  sheetActionKey,
  sheetContentPath,
  sortTableRows,
  tableRowOwnerPath,
  validateFormLocally,
  type UiFormNode,
  type UiScreenNode,
  type UiScreensReply,
} from "../../../shared/ui";
import {
  buildWebSurfaceDocument,
  WEB_SURFACE_CSP,
} from "../../../shared/webSurface";
import { frameMayLoad } from "../lib/htmlFrame";
import {
  buildDeclarativeMobileProduct,
  fetchDeclarativeScreens,
  mergeMobileProducts,
  startMobileDeclarativeDiscovery,
} from "../lib/declarativeUi";
import { Store } from "../lib/store";
import { canGoBackCanvas, canvasNavReducer, currentCanvasRoute, initialCanvasNav } from "../shell/canvasNav";
import type { Product } from "../shell/contributions";
import { MOBILE_UI_ICONS } from "../shell/declarativeIcons";
import { createFakeMobileBridge } from "./fakeTransport";

const CATALOG_PATH = path.resolve(__dirname, "../../../../plugins/bundled/priv/ui/catalog.json");

describe("Mobile declarative Helyx.UI vertical slice", () => {
  it("keeps Mobile icon map in exact sync with plugins/bundled/priv/ui/catalog.json", () => {
    const catalog = JSON.parse(fs.readFileSync(CATALOG_PATH, "utf8")) as { icons: string[] };
    expect(Object.keys(MOBILE_UI_ICONS).sort()).toEqual([...catalog.icons].sort());
  });

  it("discovers screens across unknown_op -> reload, retries transient failures, promotes default screen, and preserves component identity", async () => {
    const base = createFakeMobileBridge(() => Math.floor(Date.now() / 1000));
    let emit!: (s: ReturnType<Store["getState"]>["snapshot"]) => void;
    const origListen = base.addSnapshotListener.bind(base);
    const bridge = Object.create(base) as typeof base;
    bridge.addSnapshotListener = (l) => {
      emit = l;
      return origListen(l);
    };
    const origConnect = base.connectLocal.bind(base);
    bridge.connectLocal = async (a, p, t, f) => {
      await origConnect(a, p, t, f);
      emit({ ...store.getState().snapshot, connected: true, epoch: 1, extensions: ["changes"] });
    };

    let uiPhase: "unknown" | "transient" | "unavailable" | "ready" = "unknown";
    let unavailableLeft = 0;
    let waitResolver: ((reply: Record<string, unknown>) => void) | null = null;
    bridge.invoke = vi.fn(async (op: string, params?: Record<string, unknown>) => {
      if (op === "changes.wait") {
        if (!params || !("after" in params)) return { boot: "m1", revs: { "helyx.product": 1 } };
        return await new Promise<Record<string, unknown>>((resolve) => {
          waitResolver = resolve;
        });
      }
      if (op === "ui.screens") {
        if (uiPhase === "unknown") throw new InvokeError("unknown_op", "unknown op");
        if (uiPhase === "transient") {
          uiPhase = "ready";
          throw new Error("temporary failure");
        }
        if (uiPhase === "unavailable" && unavailableLeft > 0) {
          unavailableLeft -= 1;
          throw new InvokeError("unavailable", "reloading product");
        }
        return {
          version: 1,
          title: "Notes",
          workspace: "canvas",
          chat: true,
          screens: [
            { id: "archive", title: "Archive", icon: "clock", hidden: false, topics: [] },
            { id: "notes", title: "Notes", icon: "file", hidden: false, topics: ["app.notes"], default: true },
            { id: "note_detail", title: "Note", hidden: true, topics: ["app.notes"] },
          ],
          errors: [],
        };
      }
      return {};
    }) as typeof bridge.invoke;

    const store = new Store({
      bridge,
      storage: { get: async () => null, set: async () => {} },
    });
    await store.connectLocal("127.0.0.1", 4000, "tok");

    // Direct helper check for unknown_op.
    expect(await fetchDeclarativeScreens(store)).toBeNull();

    const replies: Array<UiScreensReply | null> = [];
    const stop = startMobileDeclarativeDiscovery(store, (r) => replies.push(r));

    // Initial discovery sees unknown_op -> publishes null, keeps listening on helyx.product.
    await vi.waitFor(() => expect(replies).toEqual([null]));
    await vi.waitFor(() => expect(waitResolver).not.toBeNull());

    // Reload transitions through transient failure -> automatic retry succeeds and promotes default: true!
    uiPhase = "transient";
    const wake = waitResolver!;
    waitResolver = null;
    wake({ boot: "m1", revs: { "helyx.product": 2 }, changed: true });

    await vi.waitFor(() => expect(replies.length).toBe(2), { timeout: 4_000 });
    const discovered = replies[1]!;
    expect(discovered.screens.map((s) => s.id)).toEqual(["notes", "archive", "note_detail"]);

    // Reload returning sustained `unavailable` (from ProductSupervisor reload marking) retries
    // WITHOUT publishing null (preserving open drafts across arbitrary reload durations)!
    await vi.waitFor(() => expect(waitResolver).not.toBeNull());
    uiPhase = "unavailable";
    unavailableLeft = 2;
    const wakeReload = waitResolver!;
    waitResolver = null;
    wakeReload({ boot: "m1", revs: { "helyx.product": 3 }, changed: true });
    await new Promise((r) => setTimeout(r, 1_700));
    expect(replies).toHaveLength(2);
    expect(replies[1]).not.toBeNull();
    stop();

    // Component cache preserves screen component identity across product rebuilds.
    const cache = new Map();
    const p1 = buildDeclarativeMobileProduct(discovered, cache, () => () => null)!;
    const p2 = buildDeclarativeMobileProduct(discovered, cache, () => () => null)!;
    expect(p1.screens![0].component).toBe(p2.screens![0].component);

    // Custom bundled screens take precedence over declarative screens with the same ID.
    const custom: Product = {
      id: "custom",
      word: "Custom",
      screens: [{ id: "notes", title: "Custom Notes", component: () => null }],
    };
    const merged = mergeMobileProducts([custom], p1);
    expect(merged).toHaveLength(2);
    expect(merged[1].screens?.map((s) => s.id)).toEqual(["archive", "note_detail"]);

    // Mobile list -> detail_screen opens on the active tab's native back stack and pops cleanly.
    const tabIds = ["notes", "archive"];
    const allIds = ["notes", "archive", "note_detail"];
    let nav = initialCanvasNav("notes");
    nav = canvasNavReducer(nav, {
      type: "open_screen",
      id: "note_detail",
      params: { id: "n42" },
      screenIds: tabIds,
      allScreenIds: allIds,
    });
    expect(currentCanvasRoute(nav)).toEqual({ screen: "note_detail", params: { id: "n42" } });
    expect(canGoBackCanvas(nav)).toBe(true);
    nav = canvasNavReducer(nav, { type: "pop_screen" });
    expect(currentCanvasRoute(nav)).toEqual({ screen: "notes" });
    expect(canGoBackCanvas(nav)).toBe(false);
  });

  it("validates nested render trees, looks up live sheets & lists, merges form.params + dirty drafts, and guards URLs", () => {
    const formV1: UiFormNode = {
      type: "form",
      id: "edit_note",
      action: "update",
      params: { id: "note-7", rev: 4 },
      fields: [
        { name: "title", type: "text", label: "Title", required: true, value: "Old title" },
        { name: "priority", type: "number", label: "Priority", min: 1, max: 5, value: 2 },
        {
          name: "status",
          type: "segmented",
          label: "Status",
          options: [
            { value: "draft", label: "Draft" },
            { value: "published", label: "Published" },
          ],
          value: "draft",
        },
        { name: "pinned", type: "toggle", label: "Pinned", value: false },
      ],
    };

    const draft = initialFormValues(formV1);
    expect(draft).toEqual({ title: "Old title", priority: 2, status: "draft", pinned: false });

    // Local validation catches blank required fields, out-of-range numbers, and invalid options.
    expect(validateFormLocally(formV1, { title: "  ", priority: 9, status: "bogus", pinned: false })).toEqual({
      title: "Title is required.",
      priority: "Priority must be at most 5.",
      status: "Choose a valid option for Status.",
    });
    expect(validateFormLocally(formV1, draft)).toEqual({});
    // form.params (id, rev) are merged underneath declared fields, and pinned baseParams wins when dirty!
    expect(buildFormSubmitParams(formV1, { title: "Hi", priority: "3", status: "published", pinned: true })).toEqual({
      id: "note-7",
      rev: 4,
      title: "Hi",
      priority: 3,
      status: "published",
      pinned: true,
    });
    expect(
      buildFormSubmitParams(
        { ...formV1, params: { id: "note-7", rev: 5 } },
        { title: "Dirty edit", priority: 2, status: "draft", pinned: false },
        { id: "note-7", rev: 4 },
      ),
    ).toMatchObject({ id: "note-7", rev: 4, title: "Dirty edit" });

    // Definite server errors rotate request_id; uncertain transport errors retain it.
    expect(isDefiniteServerError(new InvokeError("action_failed", "boom"))).toBe(true);
    expect(isDefiniteServerError(new InvokeError("timeout", "timed out"))).toBe(false);
    expect(isDefiniteServerError(new InvokeError("unavailable", "reloading"))).toBe(false);

    // Live sheet & per-list lookups distinguish duplicate sheet IDs across rows
    // AND locate lists inside open sheets!
    const sheetFormA: UiFormNode = { ...formV1, params: { id: "1" } };
    const sheetFormB: UiFormNode = { ...formV1, params: { id: "2" } };
    const nestedListKey = listKeyOf(
      { type: "list", id: "sheet_items", items: [] },
      sheetContentPath(sheetActionKey("root", 0, "nested_sheet")),
    );
    const tree: UiScreenNode = {
      type: "screen",
      title: "Notes",
      actions: [
        {
          type: "sheet",
          id: "nested_sheet",
          label: "Items",
          content: { type: "list", id: "sheet_items", items: [{ id: "s1", title: "Sheet 1" }], next: "sc1" },
        },
      ],
      children: [
        {
          type: "list",
          id: "primary",
          items: [
            { id: "1", title: "A", actions: [{ type: "sheet", id: "edit", label: "Edit", content: sheetFormA }] },
            { id: "2", title: "B", actions: [{ type: "sheet", id: "edit", label: "Edit", content: sheetFormB }] },
          ],
          next: "c1",
        },
        { type: "list", id: "secondary", items: [{ id: "2", title: "B" }] },
      ],
    };
    const primaryList = tree.children[0] as Extract<UiScreenNode["children"][number], { type: "list" }>;
    const primaryKey = listKeyOf(primaryList, `root/${nodePathSegment(primaryList, 0)}`);
    expect(findSheetByKey(tree, sheetActionKey(`${primaryKey}:item:2`, 0, "edit"))?.content).toEqual(sheetFormB);
    expect(findListByKey(tree, "root/id:secondary#secondary")?.items.map((i) => i.id)).toEqual(["2"]);
    expect(findListByKey(tree, nestedListKey)?.items.map((i) => i.id)).toEqual(["s1"]);

    // Local list filter matches title, subtitle, and badge case-insensitively.
    const items = [
      { id: "1", title: "Buy coffee", subtitle: "Light roast", badge: "urgent" },
      { id: "2", title: "Read book", subtitle: "Elixir" },
    ];
    expect(filterListItems(items, "ROAST").map((i) => i.id)).toEqual(["1"]);
    expect(filterListItems(items, "elixir").map((i) => i.id)).toEqual(["2"]);

    // Safe external URL guard.
    expect(isSafeExternalUrl("https://example.com/a")).toBe(true);
    expect(isSafeExternalUrl("http://localhost:4000")).toBe(true);
    expect(isSafeExternalUrl("mailto:team@example.com")).toBe(true);
    expect(isSafeExternalUrl("javascript:alert(1)")).toBe(false);
    expect(isSafeExternalUrl("data:text/html,hi")).toBe(false);
    expect(isSafeExternalUrl("file:///etc/passwd")).toBe(false);
    expect(isSafeExternalUrl("https://example.com/\n")).toBe(false);
    expect(isSafeExternalUrl("https:// foo")).toBe(false);

    // Duplicate sibling node IDs in raw wire JSON still resolve distinct keys via O(n) countSiblingIds!
    const dupTree: UiScreenNode = {
      type: "screen",
      title: "Dup",
      children: [
        { type: "list", id: "same", items: [{ id: "a", title: "A" }] },
        { type: "list", id: "same", items: [{ id: "b", title: "B" }] },
      ],
    };
    const dupCounts = countSiblingIds(dupTree.children);
    const dupKey0 = listKeyOf(
      dupTree.children[0] as Extract<UiScreenNode["children"][number], { type: "list" }>,
      `root/${nodePathSegment(dupTree.children[0], 0, dupCounts)}`,
    );
    const dupKey1 = listKeyOf(
      dupTree.children[1] as Extract<UiScreenNode["children"][number], { type: "list" }>,
      `root/${nodePathSegment(dupTree.children[1], 1, dupCounts)}`,
    );
    expect(dupKey0).not.toBe(dupKey1);
    expect(findListByKey(dupTree, dupKey1)?.items.map((i) => i.id)).toEqual(["b"]);

    // Boundary parsers reject malformed known nodes, non-screen roots, and unsupported versions, while accepting unknown future nodes.
    expect(parseUiScreensReply({ version: 99, screens: [] })).toBeNull();
    expect(parseUiRenderReply({ version: 1, screen: "notes", topics: [], tree: { type: "list", items: [] } })).toBeNull();
    expect(parseUiRenderReply({ version: 1, screen: "notes", topics: [], tree: { type: "screen", title: "N", children: [null] } })).toBeNull();
    expect(parseUiRenderReply({ version: 1, screen: "notes", topics: [], tree: { type: "screen", title: "N", children: [{ type: "list" }] } })).toBeNull();
    expect(
      parseUiRenderReply({
        version: 1,
        screen: "notes",
        topics: [],
        tree: { type: "screen", title: "N", children: [{ type: "future_block", title: "OK" }] },
      }),
    ).not.toBeNull();
    expect(parseUiActionOutcome({ version: 1, status: "invalid", errors: { title: "Required" } })).toEqual({
      version: 1,
      status: "invalid",
      errors: { title: "Required" },
    });
    expect(parseUiActionOutcome({ version: 1, status: "conflict", message: "Stale edit" })).toEqual({
      version: 1,
      status: "conflict",
      message: "Stale edit",
    });

    // PR 4: Mobile icon parity with `catalog.json`, table sorting, progress clamping, SVG chart math,
    // table-row sheet lookup, and strict display-only chat UIBlock validation.
    const catalog = JSON.parse(fs.readFileSync(CATALOG_PATH, "utf8")) as { icons: string[] };
    expect(Object.keys(MOBILE_UI_ICONS).sort()).toEqual([...catalog.icons].sort());

    const rows = [
      { id: "r1", cells: { name: "b", score: 20, ok: true } },
      { id: "r2", cells: { name: "a", score: null, ok: false } },
      { id: "r3", cells: { name: "c", score: 5, ok: true } },
    ];
    expect(sortTableRows(rows, "score", "asc").map((r) => r.id)).toEqual(["r3", "r1", "r2"]);
    expect(sortTableRows(rows, "score", "desc").map((r) => r.id)).toEqual(["r1", "r3", "r2"]);
    expect(sortTableRows(rows, "name", "asc").map((r) => r.id)).toEqual(["r2", "r1", "r3"]);
    // Mixed cell types remain strictly transitive (boolean < number < string).
    const mixed = [
      { id: "m1", cells: { v: -10 } },
      { id: "m2", cells: { v: "-3" } },
      { id: "m3", cells: { v: -2 } },
    ];
    expect(sortTableRows(mixed, "v", "asc").map((r) => r.id)).toEqual(["m1", "m3", "m2"]);
    expect(sortTableRows(mixed, "v", "desc").map((r) => r.id)).toEqual(["m2", "m3", "m1"]);
    expect(formatTableCell(null)).toBe("—");
    expect(formatTableCell(true)).toBe("Yes");

    expect(computeProgressPercent(25, 100)).toBe(25);
    expect(computeProgressPercent(150, 100)).toBe(100);
    expect(computeProgressPercent(-5, 100)).toBe(0);
    expect(computeProgressPercent(10, 0)).toBe(0);

    // Chart geometry: zero bar has height 0, small spans keep distinct axis ticks, narrow high-magnitude ranges don't collapse,
    // full tooltips preserve precision, and huge mixed-sign values never overflow to NaN/Infinity.
    const barGeom = computeChartGeometry("bar", [
      { label: "Mon", value: -10 },
      { label: "Tue", value: 0 },
      { label: "Wed", value: 25 },
    ], 360, 180);
    expect(barGeom.items).toHaveLength(3);
    expect(barGeom.items[1].height).toBe(0);
    expect(barGeom.items[0].height).toBeGreaterThan(0);
    expect(barGeom.minLabel).toBe("-10");
    expect(barGeom.maxLabel).toBe("25");

    const smallSpan = computeChartGeometry("line", [
      { label: "T1", value: 0.01 },
      { label: "T2", value: 0.02 },
      { label: "T3", value: 0.04 },
    ], 360, 180);
    expect(new Set([smallSpan.minLabel, smallSpan.midLabel, smallSpan.maxLabel]).size).toBe(3);
    expect(formatChartTooltipValue(0.01, "s")).toBe("0.01s");
    expect(formatChartTooltipValue(5678, "req/min")).toBe("5678 req/min");

    const narrowHigh = computeChartGeometry("line", [
      { label: "A", value: 12000 },
      { label: "B", value: 12010 },
      { label: "C", value: 12040 },
    ], 360, 180);
    expect(new Set([narrowHigh.minLabel, narrowHigh.midLabel, narrowHigh.maxLabel]).size).toBe(3);

    // Narrow 1M range, tiny 1e-8 range, and high-magnitude narrow precision range all produce 3 distinct ticks and exact midpoints!
    const millionNarrow = computeChartGeometry("line", [
      { label: "A", value: 1_000_000 },
      { label: "B", value: 1_050_000 },
      { label: "C", value: 1_100_000 },
    ], 360, 180);
    expect(new Set([millionNarrow.minLabel, millionNarrow.midLabel, millionNarrow.maxLabel]).size).toBe(3);

    const tinySpan = computeChartGeometry("line", [
      { label: "A", value: 1e-8 },
      { label: "B", value: 2e-8 },
      { label: "C", value: 3e-8 },
    ], 360, 180);
    expect(new Set([tinySpan.minLabel, tinySpan.midLabel, tinySpan.maxLabel]).size).toBe(3);

    const highPrecNarrow = computeChartGeometry("line", [
      { label: "A", value: 999_999_999_999_999 },
      { label: "B", value: 999_999_999_999_999.5 },
      { label: "C", value: 1_000_000_000_000_000 },
    ], 360, 200);
    expect(Math.abs(highPrecNarrow.items[1].cy - (highPrecNarrow.plotTop + highPrecNarrow.plotBottom) / 2)).toBeLessThan(0.01);
    expect(new Set([highPrecNarrow.minLabel, highPrecNarrow.midLabel, highPrecNarrow.maxLabel]).size).toBe(3);

    // Crossing the 1e9 and 1e-6 boundaries uses ONE consistent exponential notation across all three ticks with finite distinct values.
    for (const vals of [
      [999_880_000, 999_990_000, 1_000_100_000],
      [9.999999999e-7, 1e-6, 1.0000000001e-6],
    ]) {
      const geom = computeChartGeometry(
        "line",
        vals.map((value, i) => ({ label: `P${i}`, value })),
        360,
        180,
      );
      const ticks = [geom.minLabel, geom.midLabel, geom.maxLabel];
      expect(ticks.every((t) => /e[+-]\d+$/.test(t) && Number.isFinite(Number(t)))).toBe(true);
      expect(new Set(ticks.map(Number)).size).toBe(3);
    }

    const extremeSpan = computeChartGeometry("bar", [
      { label: "Lo", value: -1e308 },
      { label: "Hi", value: 1e308 },
    ], 360, 180);
    expect(extremeSpan.items.every((it) => Number.isFinite(it.y) && Number.isFinite(it.height))).toBe(true);

    const singleLine = computeChartGeometry("line", [{ label: "Wednesday morning long", value: 0 }], 360, 160);
    expect(singleLine.items).toHaveLength(1);
    expect(Number.isFinite(singleLine.items[0].cy)).toBe(true);
    expect(singleLine.items[0].axisLabel.length).toBeLessThanOrEqual(12);

    // Table row sheet lookup cannot collide with a table whose id contains `:row:`.
    const tableTree: UiScreenNode = {
      type: "screen",
      title: "Metrics",
      children: [
        {
          type: "table",
          id: "orders",
          columns: [{ key: "name", label: "Name" }],
          rows: [
            {
              id: "1",
              cells: { name: "Order 1" },
              actions: [{ type: "sheet", id: "inspect", label: "Inspect", content: { type: "markdown", text: "Row 1" } }],
            },
          ],
        },
        {
          type: "table",
          id: "orders:row:1",
          columns: [{ key: "name", label: "Name" }],
          rows: [],
          actions: [{ type: "sheet", id: "inspect", label: "Inspect", content: { type: "markdown", text: "Table sheet" } }],
        },
      ],
    };
    const rowSheetKey = sheetActionKey(tableRowOwnerPath("root/id:orders", "1"), 0, "inspect");
    const tableSheetKey = sheetActionKey("root/id:orders:row:1", 0, "inspect");
    expect(rowSheetKey).not.toBe(tableSheetKey);
    expect(findSheetByKey(tableTree, rowSheetKey)?.content).toEqual({ type: "markdown", text: "Row 1" });
    expect(findSheetByKey(tableTree, tableSheetKey)?.content).toEqual({ type: "markdown", text: "Table sheet" });

    // Display-only chat UIBlock parser rejects malformed optional fields, prototype icons, smuggled actions on any node, and extreme numbers.
    expect(
      parseUiChatBlock(1, {
        type: "section",
        title: "Overview",
        children: [
          { type: "badge", label: "OK", tone: "success", icon: "check" },
          { type: "progress", value: 50 },
          { type: "chart", kind: "line", points: [{ label: "T1", value: 1 }] },
          { type: "table", columns: [{ key: "a", label: "A" }], rows: [{ id: "1", cells: { a: "v" } }] },
        ],
      }),
    ).not.toBeNull();
    expect(parseUiChatBlock(99, { type: "badge", label: "OK" })).toBeNull();
    expect(parseUiChatBlock(1, { type: "future_widget", title: "X" })).toBeNull();
    expect(parseUiChatBlock(1, { type: "form", id: "f", action: "a", fields: [] })).toBeNull();
    expect(parseUiChatBlock(1, { type: "progress", value: 3, detail: { completed: 3 } })).toBeNull();
    expect(parseUiChatBlock(1, { type: "badge", label: "OK", icon: "constructor" })).toBeNull();
    expect(parseUiChatBlock(1, { type: "badge", label: "OK", actions: [{ type: "copy", label: "C", text: "x" }] })).toBeNull();
    expect(parseUiChatBlock(1, { type: "chart", kind: "bar", points: [{ label: "A", value: 1e308 }] })).toBeNull();
    expect(
      parseUiChatBlock(1, {
        type: "section",
        title: "S",
        actions: [{ type: "action", action: "x", label: "X" }],
        children: [],
      }),
    ).toBeNull();
    expect(
      parseUiChatBlock(1, {
        type: "table",
        columns: [{ key: "a", label: "A" }],
        rows: [{ id: "1", cells: { a: "v" }, actions: [{ type: "action", action: "x", label: "X" }] }],
      }),
    ).toBeNull();
    expect(
      parseUiChatBlock(1, {
        type: "table",
        detail_screen: "detail",
        columns: [{ key: "a", label: "A" }],
        rows: [{ id: "1", cells: { a: "v" } }],
      }),
    ).toBeNull();
  });

  it("drives the shared Mobile screen & form controllers across topic changes, whole-form freeze, older-render race, and stay-open sheets", async () => {
    let topic = "app.v1";
    let rev = 1;
    let lockVersion = 1;
    let createdId: string | null = null;
    let failNextRender = false;
    let removeStaySheet = false;
    let removeListSheet = false;
    let listSheetItems = [
      { id: "a", title: "apple" },
      { id: "b", title: "banana" },
    ];
    let holdFirstRender: (() => void) | null = null;
    let renderCount = 0;
    const subscribedLog: string[][] = [];
    const actions: Array<{ action: string; params: Record<string, unknown> }> = [];
    let changeHandler: (() => void) | null = null;

    const makeTree = (q = "") => {
      const needle = q.trim().toLowerCase();
      const filtered = needle
        ? listSheetItems.filter((i) => i.title.toLowerCase().includes(needle))
        : listSheetItems;
      return {
        version: 1,
        screen: "items",
        topics: [topic],
        tree: {
          type: "screen",
          title: `Items v${rev}`,
          actions: [
            ...(removeStaySheet
              ? []
              : [
                  {
                    type: "sheet",
                    id: "stay_sheet",
                    label: "Stay",
                    // Form nested inside a section inside the sheet!
                    content: {
                      type: "section",
                      id: "stay_sec",
                      title: "Editor",
                      children: [
                        {
                          type: "form",
                          id: "stay_form",
                          action: createdId ? "update" : "create",
                          params: createdId
                            ? { id: createdId, lock_version: lockVersion, scope: { ws: 1 } }
                            : {},
                          values: { name: `Item ${lockVersion}` },
                          fields: [{ name: "name", type: "text", label: "Name", required: true }],
                        },
                      ],
                    },
                  },
                ]),
            ...(removeListSheet
              ? []
              : [
                  {
                    type: "sheet",
                    id: "list_sheet",
                    label: "Browse",
                    content: {
                      type: "list",
                      id: "fruits",
                      searchable: true,
                      search_param: "q",
                      search_query: q,
                      items: filtered.map((i) => ({
                        id: i.id,
                        title: i.title,
                        actions: [{ type: "action", action: "del_fruit", label: "Del", params: { id: i.id } }],
                      })),
                    },
                  },
                ]),
          ],
          children: [
            {
              type: "form",
              id: "inline",
              action: rev === 1 ? "save_a" : "save_b",
              params: rev === 1 ? {} : { id: "rec-B", rev },
              values: rev === 1 ? { memo: "A1" } : { body: "B2" },
              fields:
                rev === 1
                  ? [{ name: "memo", type: "text", label: "Memo", required: true }]
                  : [{ name: "body", type: "text", label: "Body", required: true }],
            },
          ],
        },
      };
    };

    const screenToasts: string[] = [];
    const openedScreens: string[] = [];
    let holdDeleteAction: ((reply: Record<string, unknown>) => void) | null = null;
    const screen = createDeclarativeScreenController({
      screenId: "items",
      invoke: async (op, params = {}) => {
        if (op === "ui.render") {
          renderCount += 1;
          if (failNextRender) {
            failNextRender = false;
            throw new InvokeError("unavailable", "render failed");
          }
          if (holdFirstRender) {
            await new Promise<void>((r) => {
              holdFirstRender = r;
            });
          }
          const p = (params.params ?? {}) as Record<string, unknown>;
          return makeTree(typeof p.q === "string" ? p.q : "");
        }
        if (op === "ui.action") {
          const act = String(params.action ?? "");
          const p = (params.params ?? {}) as Record<string, unknown>;
          actions.push({ action: act, params: p });
          if (act === "sec_op") {
            if (holdDeleteAction) {
              return await new Promise<Record<string, unknown>>((resolve) => {
                holdDeleteAction = resolve;
              });
            }
            return { version: 1, status: "conflict", message: "Section op failed" };
          }
          if (act === "del_fruit") {
            listSheetItems = listSheetItems.filter((i) => i.id !== String(p.id));
            if (holdDeleteAction) {
              return await new Promise<Record<string, unknown>>((resolve) => {
                holdDeleteAction = resolve;
              });
            }
            return { version: 1, status: "ok" };
          }
          if (act === "create") {
            createdId = "new-1";
            return { version: 1, status: "ok", close_sheet: false };
          }
          if (act === "update") {
            lockVersion += 1;
            return { version: 1, status: "ok", close_sheet: false };
          }
          return { version: 1, status: "ok" };
        }
        return {};
      },
      subscribeChanges: (topics, fn) => {
        subscribedLog.push([...topics]);
        changeHandler = fn;
        return () => {};
      },
      getInitialTopics: () => ["app.v1"],
      onOpenScreen: (s) => openedScreens.push(s),
      onOpenChat: () => {},
      onToast: (m) => screenToasts.push(m),
      onCopy: () => {},
      onOpenUrl: () => {},
      surfaceSheetNotice: true,
      initialRetryMs: 20,
    });

    screen.start();
    await vi.waitFor(() => expect(screen.getSnapshot().reply?.tree.title).toBe("Items v1"));
    expect(subscribedLog.at(-1)).toEqual(["helyx.product", "app.v1"]);

    // 1) Reload switching topic from `app.v1` -> `app.v2` re-subscribes AND runs a catch-up render!
    const countBeforeReload = renderCount;
    topic = "app.v2";
    changeHandler!();
    await vi.waitFor(() => expect(subscribedLog.at(-1)).toEqual(["helyx.product", "app.v2"]));
    await vi.waitFor(() => expect(renderCount).toBeGreaterThanOrEqual(countBeforeReload + 2));

    // 2) Dirty inline form freezes the ENTIRE UiFormNode (action, empty params, AND fields!)
    //    AND an older in-flight render cannot clear `submitting` before the post-save refresh finishes!
    const inlineForm = screen.getSnapshot().reply!.tree.children[0] as UiFormNode;
    const formCtrl = createDeclarativeFormController({
      initialForm: inlineForm,
      formPath: "root/id:inline",
      defaultScreenId: "items",
      inSheet: false,
      invoke: async (_op, params = {}) => {
        actions.push({ action: String(params.action ?? ""), params: (params.params ?? {}) as Record<string, unknown> });
        return { version: 1, status: "ok" };
      },
      onSuccess: (ev) => screen.handleFormSuccess(ev),
      onRefresh: () => screen.reloadFormAt("root/id:inline", inlineForm.id),
      onToast: () => {},
    });

    formCtrl.setField("memo", "My A edit");
    rev = 2;
    await screen.refresh();
    formCtrl.syncForm(screen.getSnapshot().reply!.tree.children[0] as UiFormNode);
    // Still frozen on A's fields (`memo`), A's action (`save_a`), and A's empty params (`{}`)!
    expect(formCtrl.getSnapshot().form.action).toBe("save_a");
    expect(formCtrl.getSnapshot().form.fields.map((f) => f.name)).toEqual(["memo"]);

    // Start an older background render, then submit -> older render finishes, submitting STILL true until post-save render finishes!
    holdFirstRender = () => {};
    const olderRender = screen.refresh();
    const resolveOlder = holdFirstRender!;
    holdFirstRender = null;

    const savePromise = formCtrl.submit();
    await vi.waitFor(() => expect(formCtrl.getSnapshot().submitting).toBe(true));
    let resolvePostSave!: () => void;
    holdFirstRender = () => {};
    resolveOlder();
    await olderRender;
    await vi.waitFor(() => expect(holdFirstRender).not.toBeNull());
    resolvePostSave = holdFirstRender!;
    holdFirstRender = null;
    // Duplicate submit while waiting for post-save render is blocked!
    const countAfterFirstSave = actions.length;
    await formCtrl.submit();
    expect(actions.length).toBe(countAfterFirstSave);
    expect(actions.at(-1)).toEqual({ action: "save_a", params: { memo: "My A edit" } });
    resolvePostSave();
    await savePromise;
    expect(formCtrl.getSnapshot().submitting).toBe(false);
    expect(formCtrl.getSnapshot().form.action).toBe("save_b");

    // 3) Failed post-save refresh blocks duplicate submit AND blocks edits (`refreshBlocked: true`) even when
    //    the action returns `close_sheet: true`, AND failed `reloadLatest` preserves draft and conflict banner!
    let nextInlineOutcome: Record<string, unknown> = { version: 1, status: "ok", close_sheet: true };
    const inlineCtrl2 = createDeclarativeFormController({
      initialForm: screen.getSnapshot().reply!.tree.children[0] as UiFormNode,
      formPath: "root/id:inline",
      defaultScreenId: "items",
      inSheet: false,
      invoke: async (_op, params = {}) => {
        actions.push({ action: String(params.action ?? ""), params: (params.params ?? {}) as Record<string, unknown> });
        return nextInlineOutcome;
      },
      onSuccess: (ev) => screen.handleFormSuccess(ev),
      onRefresh: () => screen.reloadFormAt("root/id:inline", "inline"),
      onToast: (m, inst) => screen.showFeedback(m, inst),
    });
    failNextRender = true;
    const countBeforeFailedRefresh = actions.length;
    await inlineCtrl2.submit();
    expect(inlineCtrl2.getSnapshot().refreshBlocked).toBe(true);
    // Edits and duplicate submits while refreshBlocked MUST be ignored!
    inlineCtrl2.setField("body", "Ignored while blocked");
    expect(inlineCtrl2.getSnapshot().draft.body).toBe("B2");
    expect(inlineCtrl2.getSnapshot().dirty).toBe(false);
    await inlineCtrl2.submit();
    expect(actions.length).toBe(countBeforeFailedRefresh + 1);
    // Once a fresh render succeeds and syncForm runs, form unlocks cleanly!
    await screen.refresh();
    inlineCtrl2.syncForm(screen.getSnapshot().reply!.tree.children[0] as UiFormNode);
    expect(inlineCtrl2.getSnapshot().refreshBlocked).toBe(false);

    // Conflict + failed reloadLatest preserves draft, dirty flag, and conflict banner!
    inlineCtrl2.setField("body", "Unsaved draft");
    nextInlineOutcome = { version: 1, status: "conflict", message: "Version mismatch" };
    await inlineCtrl2.submit();
    expect(inlineCtrl2.getSnapshot().banner).toEqual({ kind: "conflict", message: "Version mismatch" });
    failNextRender = true;
    await inlineCtrl2.reloadLatest();
    expect(inlineCtrl2.getSnapshot().draft.body).toBe("Unsaved draft");
    expect(inlineCtrl2.getSnapshot().dirty).toBe(true);
    expect(inlineCtrl2.getSnapshot().banner).toEqual({ kind: "conflict", message: "Version mismatch" });

    // Failed inline reloadLatest after opening an unrelated sheet must NOT pollute that sheet's sheetNotice!
    screen.triggerAction(screen.getSnapshot().reply!.tree.actions![0], "root", 0);
    const toastsBeforeInlineReloadFail = screenToasts.length;
    failNextRender = true;
    await inlineCtrl2.reloadLatest();
    expect(screen.getSnapshot().sheetNotice).toBeNull();
    expect(screenToasts.length).toBe(toastsBeforeInlineReloadFail);
    screen.closeSheet();

    // 4) Stay-open sheet with a form INSIDE A SECTION (`close_sheet: false`):
    //    Save 1 creates (`{}` -> `{ id: "new-1", lock_version: 1, scope: { ws: 1 } }`),
    //    Save 2 updates with `lock_version: 1`, Save 3 removes sheet from tree -> sheet closes cleanly!
    const sheetAct = screen.getSnapshot().reply!.tree.actions![0];
    screen.triggerAction(sheetAct, "root", 0);
    const openSheet = screen.getSnapshot().activeSheet!;
    const nestedForm = (openSheet.sheet.content as Extract<UiScreenNode["children"][number], { type: "section" }>).children[0] as UiFormNode;
    const nestedFormPath = `${sheetContentPath(openSheet.key)}/id:stay_form`;
    let sheetConflictOnce = false;
    const sheetFormCtrl = createDeclarativeFormController({
      initialForm: nestedForm,
      formPath: nestedFormPath,
      defaultScreenId: "items",
      inSheet: true,
      sheetInstance: openSheet.instance,
      invoke: async (_op, params = {}) => {
        const act = String(params.action ?? "");
        const p = (params.params ?? {}) as Record<string, unknown>;
        actions.push({ action: act, params: p });
        if (sheetConflictOnce) {
          sheetConflictOnce = false;
          return { version: 1, status: "conflict", message: "Sheet conflict" };
        }
        if (act === "create") {
          createdId = "new-1";
          return { version: 1, status: "ok", close_sheet: false };
        }
        lockVersion += 1;
        return { version: 1, status: "ok", close_sheet: false };
      },
      onSuccess: (ev) => screen.handleFormSuccess(ev),
      onRefresh: () => screen.reloadFormAt(nestedFormPath, nestedForm.id),
      onCloseSheet: (inst) => screen.closeSheet(inst),
      onClearSheetNotice: (inst) => screen.clearSheetNotice(inst),
      onToast: (m, inst) => screen.showFeedback(m, inst),
    });

    await sheetFormCtrl.submit();
    expect(actions.at(-1)).toEqual({ action: "create", params: { name: "Item 1" } });
    await sheetFormCtrl.submit();
    expect(actions.at(-1)).toEqual({
      action: "update",
      params: { id: "new-1", lock_version: 1, scope: { ws: 1 }, name: "Item 1" },
    });
    // Failed sheet reloadLatest MUST keep sheet open, keep draft & conflict banner, and surface `sheetNotice` inside the modal!
    // Also verify concurrent operations in the same sheet never erase a NEWER error:
    // (a) A pending section action succeeding after a form reload fails keeps the newer reload error!
    sheetFormCtrl.setField("name", "Draft on conflict");
    sheetConflictOnce = true;
    await sheetFormCtrl.submit();
    expect(sheetFormCtrl.getSnapshot().banner).toEqual({ kind: "conflict", message: "Sheet conflict" });
    holdDeleteAction = () => {};
    screen.triggerAction({ type: "action", action: "sec_op", label: "Aux" }, nestedFormPath, 0);
    await vi.waitFor(() => expect(screen.getSnapshot().actionBusy).toBe(true));
    const resolveSecOk = holdDeleteAction!;
    holdDeleteAction = null;
    failNextRender = true;
    await sheetFormCtrl.reloadLatest();
    expect(screen.getSnapshot().sheetNotice).toBe("Could not reload latest data.");
    resolveSecOk({ version: 1, status: "ok", refresh: false });
    await vi.waitFor(() => expect(screen.getSnapshot().actionBusy).toBe(false));
    expect(screen.getSnapshot().sheetNotice).toBe("Could not reload latest data.");
    expect(screen.getSnapshot().activeSheet).not.toBeNull();
    expect(sheetFormCtrl.getSnapshot().draft.name).toBe("Draft on conflict");
    expect(sheetFormCtrl.getSnapshot().banner).toEqual({ kind: "conflict", message: "Sheet conflict" });

    // (b) Starting a new form save clears the OLD reload notice, and if a section action fails
    //     DURING that save's post-save refresh, the refresh preserves the NEWER section action error!
    holdFirstRender = () => {};
    const saveWithConcurrentErr = sheetFormCtrl.submit();
    await vi.waitFor(() => expect(holdFirstRender).not.toBeNull());
    expect(screen.getSnapshot().sheetNotice).toBeNull();
    const resolveSaveRefresh = holdFirstRender!;
    holdFirstRender = null;
    screen.triggerAction({ type: "action", action: "sec_op", label: "Aux" }, nestedFormPath, 0);
    await vi.waitFor(() => expect(screen.getSnapshot().sheetNotice).toBe("Section op failed"));
    resolveSaveRefresh();
    await saveWithConcurrentErr;
    expect(screen.getSnapshot().sheetNotice).toBe("Section op failed");
    // Delayed reloadLatest from sheet A must NOT close a newly opened sheet B or emit a stale toast!
    let resolveDelayedReload!: () => void;
    holdFirstRender = () => {};
    const delayedReload = sheetFormCtrl.reloadLatest();
    await vi.waitFor(() => expect(holdFirstRender).not.toBeNull());
    resolveDelayedReload = holdFirstRender!;
    holdFirstRender = null;
    screen.closeSheet();
    screen.triggerAction(screen.getSnapshot().reply!.tree.actions![0], "root", 0);
    const sheetBInstance = screen.getSnapshot().activeSheet!.instance;
    const toastsBeforeDelayedSettle = screenToasts.length;
    resolveDelayedReload();
    await delayedReload;
    expect(screen.getSnapshot().activeSheet?.instance).toBe(sheetBInstance);
    expect(screenToasts.length).toBe(toastsBeforeDelayedSettle);

    // Reopen stay-open sheet, verify successful reloadLatest closes its own sheet & toasts,
    // then verify disappearing source closes it cleanly on stay-open save!
    const openSheet2 = screen.getSnapshot().activeSheet!;
    const nestedForm2 = (openSheet2.sheet.content as Extract<UiScreenNode["children"][number], { type: "section" }>).children[0] as UiFormNode;
    const sheetFormCtrl2 = createDeclarativeFormController({
      initialForm: nestedForm2,
      formPath: `${sheetContentPath(openSheet2.key)}/id:stay_form`,
      defaultScreenId: "items",
      inSheet: true,
      sheetInstance: openSheet2.instance,
      invoke: async () => ({ version: 1, status: "ok", close_sheet: false }),
      onSuccess: (ev) => screen.handleFormSuccess(ev),
      onRefresh: () => screen.reloadFormAt(`${sheetContentPath(openSheet2.key)}/id:stay_form`, nestedForm2.id),
      onCloseSheet: (inst) => screen.closeSheet(inst),
      onToast: (m, inst) => screen.showFeedback(m, inst),
    });
    const rendersBeforeOwnedReload = renderCount;
    await sheetFormCtrl2.reloadLatest();
    expect(renderCount).toBeGreaterThan(rendersBeforeOwnedReload);
    expect(screen.getSnapshot().activeSheet).toBeNull();
    expect(screenToasts.at(-1)).toMatch(/Reloaded/);

    screen.triggerAction(screen.getSnapshot().reply!.tree.actions![0], "root", 0);
    const openSheet3 = screen.getSnapshot().activeSheet!;
    const nestedForm3 = (openSheet3.sheet.content as Extract<UiScreenNode["children"][number], { type: "section" }>).children[0] as UiFormNode;
    const sheetFormCtrl3 = createDeclarativeFormController({
      initialForm: nestedForm3,
      formPath: `${sheetContentPath(openSheet3.key)}/id:stay_form`,
      defaultScreenId: "items",
      inSheet: true,
      sheetInstance: openSheet3.instance,
      invoke: async () => ({ version: 1, status: "ok", close_sheet: false }),
      onSuccess: (ev) => screen.handleFormSuccess(ev),
      onRefresh: () => screen.reloadFormAt(`${sheetContentPath(openSheet3.key)}/id:stay_form`, nestedForm3.id),
      onCloseSheet: (inst) => screen.closeSheet(inst),
      onToast: (m, inst) => screen.showFeedback(m, inst),
    });
    removeStaySheet = true;
    await sheetFormCtrl3.submit();
    expect(screen.getSnapshot().activeSheet).toBeNull();

    // 5) Non-form sheet containing a searchable list updates live on server search AND row delete;
    //    when an in-flight delete's own change event removes the sheet BEFORE the action returns,
    //    auto-close defers so the reply's toast & navigation still run, then closes even with `refresh: false`!
    const browseAct = screen.getSnapshot().reply!.tree.actions![0];
    screen.triggerAction(browseAct, "root", 0);
    expect((screen.getSnapshot().activeSheet!.sheet.content as Extract<UiScreenNode["children"][number], { type: "list" }>).items.map((i) => i.title)).toEqual([
      "apple",
      "banana",
    ]);
    screen.setSearchQuery("q", "ban");
    await vi.waitFor(() =>
      expect(
        (screen.getSnapshot().activeSheet!.sheet.content as Extract<UiScreenNode["children"][number], { type: "list" }>).items.map((i) => i.title),
      ).toEqual(["banana"]),
    );
    screen.setSearchQuery("q", "");
    await vi.waitFor(() =>
      expect(
        (screen.getSnapshot().activeSheet!.sheet.content as Extract<UiScreenNode["children"][number], { type: "list" }>).items.map((i) => i.title),
      ).toEqual(["apple", "banana"]),
    );
    const delAppleAct = (screen.getSnapshot().activeSheet!.sheet.content as Extract<UiScreenNode["children"][number], { type: "list" }>).items[0].actions![0];
    screen.triggerAction(delAppleAct, "root", 0);
    await vi.waitFor(() =>
      expect(
        (screen.getSnapshot().activeSheet!.sheet.content as Extract<UiScreenNode["children"][number], { type: "list" }>).items.map((i) => i.title),
      ).toEqual(["banana"]),
    );
    const delBananaAct = (screen.getSnapshot().activeSheet!.sheet.content as Extract<UiScreenNode["children"][number], { type: "list" }>).items[0].actions![0];
    holdDeleteAction = () => {};
    screen.triggerAction(delBananaAct, "root", 0);
    await vi.waitFor(() => expect(screen.getSnapshot().actionBusy).toBe(true));
    const resolveDelete = holdDeleteAction!;
    holdDeleteAction = null;
    // Server publishes removal before returning the action reply!
    removeListSheet = true;
    await screen.refresh();
    // Sheet stays open while the delete reply is in flight so it retains toast/navigation ownership!
    expect(screen.getSnapshot().activeSheet).not.toBeNull();
    resolveDelete({
      version: 1,
      status: "ok",
      toast: "Deleted banana",
      navigate: { screen: "home" },
      refresh: false,
    });
    await vi.waitFor(() => expect(screen.getSnapshot().actionBusy).toBe(false));
    expect(screenToasts.at(-1)).toBe("Deleted banana");
    expect(openedScreens.at(-1)).toBe("home");
    expect(screen.getSnapshot().activeSheet).toBeNull();

    // Unmounting (`stop()`) while a sheet reload is pending must NOT emit a post-unmount failure toast!
    removeStaySheet = false;
    await screen.refresh();
    screen.triggerAction(screen.getSnapshot().reply!.tree.actions![0], "root", 0);
    const openSheetUnmount = screen.getSnapshot().activeSheet!;
    const nestedFormUnmount = (openSheetUnmount.sheet.content as Extract<UiScreenNode["children"][number], { type: "section" }>).children[0] as UiFormNode;
    const sheetFormUnmount = createDeclarativeFormController({
      initialForm: nestedFormUnmount,
      formPath: `${sheetContentPath(openSheetUnmount.key)}/id:stay_form`,
      defaultScreenId: "items",
      inSheet: true,
      sheetInstance: openSheetUnmount.instance,
      invoke: async () => ({ version: 1, status: "ok" }),
      onSuccess: (ev) => screen.handleFormSuccess(ev),
      onRefresh: () => screen.reloadFormAt(`${sheetContentPath(openSheetUnmount.key)}/id:stay_form`, nestedFormUnmount.id),
      onCloseSheet: (inst) => screen.closeSheet(inst),
      onToast: (m, inst) => screen.showFeedback(m, inst),
    });
    holdFirstRender = () => {};
    const pendingUnmountReload = sheetFormUnmount.reloadLatest();
    const toastsBeforeStop = screenToasts.length;
    screen.stop();
    await pendingUnmountReload;
    expect(screenToasts.length).toBe(toastsBeforeStop);
  });

  it("supports Helyx.UI widget fallback parsing, Web Surface screen discovery/re-keying, and locked Mobile WebView transport", () => {
    // 1) `widget` node is valid in screen trees (including nested sheet/list inside fallback)
    //    and strictly rejected in display-only chat UI blocks.
    const widgetScreen = parseUiRenderReply({
      version: 1,
      screen: "home",
      topics: [],
      tree: {
        type: "screen",
        title: "Home",
        children: [
          {
            type: "widget",
            id: "w1",
            name: "spark_card",
            props: { count: 3 },
            fallback: {
              type: "list",
              id: "fb_list",
              items: [{ id: "1", title: "Fallback item" }],
            },
          },
        ],
      },
    });
    expect(widgetScreen).not.toBeNull();
    expect(findListByKey(widgetScreen!.tree, "root/id:w1/fallback#fb_list")?.items[0].title).toBe(
      "Fallback item",
    );
    expect(
      parseUiRenderReply({
        version: 1,
        screen: "home",
        topics: [],
        tree: { type: "screen", title: "Home", children: [{ type: "widget", name: "" }] },
      }),
    ).toBeNull();
    expect(parseUiChatBlock(1, { type: "widget", name: "spark_card", props: {} })).toBeNull();

    // 2) `ui.screens` parses `renderer: "web"`, `rev`, `ops`, `chrome`, and re-keys cached components
    //    when a screen switches between declarative and web renderers.
    const parsedWeb = parseUiScreensReply({
      version: 1,
      title: "Studio",
      workspace: "canvas",
      chat: true,
      screens: [
        {
          id: "scene",
          title: "3D Scene",
          renderer: "web",
          rev: "abc123",
          ops: ["scene.get", "scene.update"],
          topics: ["app.scene"],
          chrome: "minimal",
        },
      ],
      errors: [],
    });
    expect(parsedWeb).not.toBeNull();
    expect(parsedWeb!.screens[0]).toMatchObject({
      id: "scene",
      renderer: "web",
      rev: "abc123",
      ops: ["scene.get", "scene.update"],
      chrome: "minimal",
    });

    const cache = new Map();
    const pWeb = buildDeclarativeMobileProduct(parsedWeb!, cache, () => () => null)!;
    const pWebAgain = buildDeclarativeMobileProduct(parsedWeb!, cache, () => () => null)!;
    expect(pWeb.screens![0].component).toBe(pWebAgain.screens![0].component);

    const parsedDecl = parseUiScreensReply({
      version: 1,
      title: "Studio",
      workspace: "canvas",
      chat: true,
      screens: [{ id: "scene", title: "3D Scene", renderer: "declarative", topics: [] }],
      errors: [],
    });
    const pDecl = buildDeclarativeMobileProduct(parsedDecl!, cache, () => () => null)!;
    expect(pDecl.screens![0].component).not.toBe(pWeb.screens![0].component);

    // 3) Mobile Web Surface document uses reactNativeWebView transport, strict CSP (`frame-src 'none'`),
    //    and `frameMayLoad` blocks external navigation.
    const doc = buildWebSurfaceDocument({
      js: `window.helyx.toast("hi");`,
      css: `.x { color: var(--ink); }`,
      theme: {
        scheme: "dark",
        tokens: { stage: "#111111", ink: "#eeeeee" },
        safeArea: { top: 44, right: 0, bottom: 34, left: 0 },
      },
      channelToken: "mobtok123",
      transport: "reactNativeWebView",
    });
    expect(doc).toContain(WEB_SURFACE_CSP);
    expect(doc).toContain("ReactNativeWebView");
    expect(doc).toContain("__helyxSurfaceRecv");
    expect(doc).toContain("--safe-top: 44px");
    expect(frameMayLoad("about:blank")).toBe(true);
    expect(frameMayLoad("https://evil.example/phish")).toBe(false);
    expect(frameMayLoad("javascript:alert(1)")).toBe(false);
  });
});
