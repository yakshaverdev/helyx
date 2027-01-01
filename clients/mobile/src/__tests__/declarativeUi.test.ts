// Mobile declarative `Helyx.UI` catalog sync, discovery controller, composition,
// shared form/list/tree/action helpers, and native per-tab `detail_screen` navigation tests.

import fs from "node:fs";
import path from "node:path";
import { describe, expect, it, vi } from "vitest";
import { InvokeError } from "../../../shared/invoke";
import {
  buildFormSubmitParams,
  filterListItems,
  findListByKey,
  findSheetByKey,
  initialFormValues,
  isDefiniteServerError,
  isSafeExternalUrl,
  listKeyOf,
  mergeFormDraft,
  nodePathSegment,
  parseUiActionOutcome,
  parseUiRenderReply,
  parseUiScreensReply,
  sheetActionKey,
  sheetContentPath,
  validateFormLocally,
  type PaginationMap,
  type UiFormNode,
  type UiScreenNode,
  type UiScreensReply,
} from "../../../shared/ui";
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

    let uiPhase: "unknown" | "transient" | "unavailable" | "reload_unknown" | "ready" = "unknown";
    let reloadingStatus = false;
    let waitResolver: ((reply: Record<string, unknown>) => void) | null = null;
    bridge.invoke = vi.fn(async (op: string, params?: Record<string, unknown>) => {
      if (op === "product.status") {
        const cur = reloadingStatus;
        reloadingStatus = false;
        return { mode: "full", running: true, reloading: cur };
      }
      if (op === "changes.wait") {
        if (!params || !("after" in params)) return { boot: "m1", revs: { "helyx.product": 1 } };
        return await new Promise<Record<string, unknown>>((resolve) => {
          waitResolver = resolve;
        });
      }
      if (op === "ui.screens") {
        if (uiPhase === "unknown") throw new InvokeError("unknown_op", "unknown op");
        if (uiPhase === "reload_unknown") {
          uiPhase = "ready";
          throw new InvokeError("unknown_op", "transient reload unload");
        }
        if (uiPhase === "transient") {
          uiPhase = "ready";
          throw new Error("temporary failure");
        }
        if (uiPhase === "unavailable") {
          uiPhase = "ready";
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

    // Reload with temporary `unknown_op` while `product.status` reports `reloading: true`
    // retries WITHOUT publishing null (preserving open drafts across arbitrary reload durations)!
    await vi.waitFor(() => expect(waitResolver).not.toBeNull());
    uiPhase = "reload_unknown";
    reloadingStatus = true;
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

    // User edits title; background refresh updates priority and pinned -> dirty title stays intact!
    const dirty = new Set(["title"]);
    const edited = { ...draft, title: "User draft" };
    const formV2: UiFormNode = {
      ...formV1,
      values: { title: "Server title", priority: 4, pinned: true },
    };
    const merged = mergeFormDraft(edited, dirty, formV2);
    expect(merged).toEqual({ title: "User draft", priority: 4, status: "draft", pinned: true });

    // Local validation catches blank required fields, out-of-range numbers, and invalid options.
    expect(validateFormLocally(formV1, { title: "  ", priority: 9, status: "bogus", pinned: false })).toEqual({
      title: "Title is required.",
      priority: "Priority must be at most 5.",
      status: "Choose a valid option for Status.",
    });
    expect(validateFormLocally(formV1, merged)).toEqual({});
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

    // Live sheet & per-list lookups distinguish duplicate sheet IDs across rows,
    // resolve sheets on paginated page-2 rows, AND locate lists inside open sheets!
    const sheetFormA: UiFormNode = { ...formV2, params: { id: "1" } };
    const sheetFormB: UiFormNode = { ...formV2, params: { id: "2" } };
    const sheetFormPage2: UiFormNode = { ...formV2, params: { id: "3" } };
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
    const pagination: PaginationMap = {
      [primaryKey]: {
        items: [
          { id: "3", title: "C (page 2)", actions: [{ type: "sheet", id: "edit", label: "Edit", content: sheetFormPage2 }] },
        ],
        next: null,
      },
    };
    expect(findSheetByKey(tree, sheetActionKey(`${primaryKey}:item:2`, 0, "edit"), pagination)?.content).toEqual(sheetFormB);
    expect(findSheetByKey(tree, sheetActionKey(`${primaryKey}:item:3`, 0, "edit"), pagination)?.content).toEqual(sheetFormPage2);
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

    // Duplicate sibling node IDs in raw wire JSON still resolve distinct keys via index fallback!
    const dupTree: UiScreenNode = {
      type: "screen",
      title: "Dup",
      children: [
        { type: "list", id: "same", items: [{ id: "a", title: "A" }] },
        { type: "list", id: "same", items: [{ id: "b", title: "B" }] },
      ],
    };
    const dupKey0 = listKeyOf(
      dupTree.children[0] as Extract<UiScreenNode["children"][number], { type: "list" }>,
      `root/${nodePathSegment(dupTree.children[0], 0, dupTree.children)}`,
    );
    const dupKey1 = listKeyOf(
      dupTree.children[1] as Extract<UiScreenNode["children"][number], { type: "list" }>,
      `root/${nodePathSegment(dupTree.children[1], 1, dupTree.children)}`,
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
  });
});
