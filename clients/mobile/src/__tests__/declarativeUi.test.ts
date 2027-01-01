// Mobile declarative `Helyx.UI` discovery, composition, shared form/list/action
// helpers, and native per-tab `detail_screen` navigation tests.

import { describe, expect, it, vi } from "vitest";
import { InvokeError } from "../../../shared/invoke";
import {
  buildFormSubmitParams,
  filterListItems,
  initialFormValues,
  isSafeExternalUrl,
  mergeFormDraft,
  parseUiActionOutcome,
  parseUiRenderReply,
  parseUiScreensReply,
  validateFormLocally,
  type UiFormNode,
} from "../../../shared/ui";
import { createFakeMobileBridge } from "./fakeTransport";
import { Store } from "../lib/store";
import { canGoBackCanvas, canvasNavReducer, currentCanvasRoute, initialCanvasNav } from "../shell/canvasNav";
import type { Product } from "../shell/contributions";
import {
  buildDeclarativeMobileProduct,
  fetchDeclarativeScreens,
  mergeMobileProducts,
} from "../lib/declarativeUi";

describe("Mobile declarative Helyx.UI vertical slice", () => {
  it("discovers screens cleanly across unknown_op, transient errors, and product composition", async () => {
    const bridge = createFakeMobileBridge();
    const store = new Store({
      bridge,
      storage: { get: async () => null, set: async () => {} },
    });

    // unknown_op degrades to null (no screens right now).
    vi.spyOn(bridge, "invoke").mockRejectedValueOnce(new InvokeError("unknown_op", "unknown op"));
    expect(await fetchDeclarativeScreens(store)).toBeNull();

    // Transient network error returns "transient_error" so last known screens are preserved.
    vi.spyOn(bridge, "invoke").mockRejectedValueOnce(new Error("timeout"));
    expect(await fetchDeclarativeScreens(store)).toBe("transient_error");

    // Valid ui.screens reply projects into a Mobile Product with hidden detail screen preserved.
    vi.spyOn(bridge, "invoke").mockResolvedValueOnce({
      version: 1,
      title: "Notes",
      workspace: "canvas",
      chat: true,
      screens: [
        { id: "notes", title: "Notes", icon: "file", hidden: false, topics: ["app.notes"], default: true },
        { id: "note_detail", title: "Note", hidden: true, topics: ["app.notes"] },
      ],
      errors: [],
    });
    const parsed = await fetchDeclarativeScreens(store);
    expect(parsed && parsed !== "transient_error").toBe(true);
    const product = buildDeclarativeMobileProduct(
      parsed as Exclude<typeof parsed, null | "transient_error">,
      () => () => null,
    )!;
    expect(product.word).toBe("Notes");
    expect(product.screens?.map((s) => [s.id, s.hidden])).toEqual([
      ["notes", false],
      ["note_detail", true],
    ]);

    // Custom bundled screens take precedence over declarative screens with the same ID.
    const custom: Product = {
      id: "custom",
      word: "Custom",
      screens: [{ id: "notes", title: "Custom Notes", component: () => null }],
    };
    const merged = mergeMobileProducts([custom], product);
    expect(merged).toHaveLength(2);
    expect(merged[1].screens?.map((s) => s.id)).toEqual(["note_detail"]);

    // Mobile list -> detail_screen opens on the active tab's native back stack and pops cleanly.
    const tabIds = ["notes"];
    const allIds = ["notes", "note_detail"];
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

  it("preserves dirty form drafts across background refreshes, validates inputs, filters lists, and guards external URLs", () => {
    const formV1: UiFormNode = {
      type: "form",
      id: "edit_note",
      action: "update",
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
    expect(buildFormSubmitParams(formV1, { title: "Hi", priority: "3", status: "published", pinned: true })).toEqual({
      title: "Hi",
      priority: 3,
      status: "published",
      pinned: true,
    });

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

    // Boundary parsers reject unsupported schema versions and parse typed outcomes cleanly.
    expect(parseUiScreensReply({ version: 99, screens: [] })).toBeNull();
    expect(parseUiRenderReply({ version: 99, screen: "notes", topics: [], tree: { type: "screen", title: "N", children: [] } })).toBeNull();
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
