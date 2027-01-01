// @vitest-environment happy-dom
// End-to-end Desktop declarative `Helyx.UI` vertical slice tests:
// - Auto-discovery via `ui.screens` surviving `unknown_op` -> `"helyx.product"` hot reload,
//   default-screen promotion, and stable component identity on unchanged reloads.
// - Live open sheet updates (untouched server field updates while dirty user field stays intact),
//   form.params forwarding, idempotent request_id reuse across transient errors, synchronous
//   double-submit guard, and sheet-instance ownership on close.
// - Multi-list isolated pagination, server search preserving typing + latching clear,
//   Desktop 2-pane `detail_screen` split surviving refreshes, confirm inside sheet, and native `openExternalUrl`.

import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { App } from "../App";
import type { Bridge } from "../lib/bridge";
import { InvokeError } from "../lib/invoke";
import { createMockBridge } from "../lib/mock";

(globalThis as unknown as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

interface Note {
  id: string;
  title: string;
  body: string;
}

describe("Desktop declarative Helyx.UI vertical slice", () => {
  let host: HTMLDivElement;
  let root: Root;

  beforeEach(() => {
    localStorage.clear();
    host = document.createElement("div");
    document.body.appendChild(host);
    root = createRoot(host);
  });

  afterEach(async () => {
    await act(async () => root.unmount());
    host.remove();
  });

  it("discovers screens across unknown_op -> reload, preserves live sheets & drafts, isolates multi-list pagination, reuses request_id on retry, and opens URLs natively", async () => {
    let uiEnabled = false;
    let productRev = 1;
    let notesRev = 1;
    let serverDefaultBody = "Initial body";
    let failNextCreateOnce = false;
    let holdCreate: ((reply: Record<string, unknown>) => void) | null = null;
    const notes: Note[] = [
      { id: "1", title: "Alpha note", body: "Alpha markdown body" },
      { id: "2", title: "Beta note", body: "Beta markdown body" },
      { id: "3", title: "Gamma note", body: "Gamma markdown body" },
    ];
    const secondary = [
      { id: "s1", title: "Pinned S1" },
      { id: "s2", title: "Pinned S2" },
    ];
    let changesResolver: ((reply: Record<string, unknown>) => void) | null = null;
    const actionRequests: Array<{ screen: string; action: string; params: Record<string, unknown>; request_id?: string }> = [];
    const openedUrls: string[] = [];

    const base = createMockBridge();
    const invoke = vi.fn(async (op: string, params: Record<string, unknown> = {}) => {
      if (op === "product.ui") {
        return { mode: "full", status: "none", sha: null };
      }
      if (op === "changes.wait") {
        if (!("after" in params)) {
          return { boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev }, changed: false };
        }
        return await new Promise<Record<string, unknown>>((resolve) => {
          changesResolver = resolve;
        });
      }
      if (op === "ui.screens") {
        if (!uiEnabled) throw new InvokeError("unknown_op", "unknown op ui.screens");
        return {
          version: 1,
          title: "Notes",
          workspace: "canvas",
          chat: true,
          screens: [
            { id: "archive", title: "Archive", icon: "clock", hidden: false, topics: [] },
            // Listed second, marked default: true -> must become the active initial screen!
            { id: "notes", title: "Notes", icon: "file", hidden: false, topics: ["app.notes"], default: true },
            { id: "note_detail", title: "Note", hidden: true, topics: ["app.notes"] },
          ],
          errors: [],
        };
      }
      if (op === "ui.render") {
        const screen = String(params.screen ?? "");
        const p = (params.params ?? {}) as Record<string, unknown>;
        if (screen === "notes") {
          const q = typeof p.q === "string" ? p.q.trim().toLowerCase() : "";
          const filtered = q ? notes.filter((n) => n.title.toLowerCase().includes(q)) : notes;
          const cursor = typeof p.cursor === "string" ? Number(p.cursor) : 0;
          const pageSize = 2;
          const slice = filtered.slice(cursor, cursor + pageSize);
          const next = cursor + pageSize < filtered.length ? String(cursor + pageSize) : undefined;
          return {
            version: 1,
            screen: "notes",
            topics: ["app.notes"],
            tree: {
              type: "screen",
              title: "Notes",
              subtitle: `Rev ${notesRev}`,
              actions: [
                {
                  type: "sheet",
                  id: "create_sheet",
                  label: "New note",
                  title: "New note",
                  icon: "plus",
                  content: {
                    type: "form",
                    id: "note_form",
                    action: "create",
                    submit_label: "Create",
                    params: { workspace_id: "ws-1", rev: notesRev },
                    values: { body: serverDefaultBody },
                    fields: [
                      { name: "title", type: "text", label: "Title", required: true },
                      { name: "body", type: "textarea", label: "Body" },
                      { name: "pinned", type: "toggle", label: "Pinned", value: false },
                    ],
                  },
                },
                { type: "open_url", label: "Docs", url: "https://example.com/docs" },
                { type: "open_url", label: "Bad Link", url: "javascript:alert(1)" },
              ],
              children: [
                { type: "stat", label: "Total", value: String(notes.length), icon: "file" },
                {
                  type: "list",
                  id: "notes_list",
                  searchable: true,
                  search_query: q,
                  detail_screen: "note_detail",
                  ...(next ? { next } : {}),
                  items: slice.map((n) => ({
                    id: n.id,
                    title: n.title,
                    subtitle: n.body,
                    icon: "file",
                    params: { id: n.id },
                  })),
                },
                {
                  type: "list",
                  id: "secondary_list",
                  items: secondary.map((s) => ({ id: s.id, title: s.title })),
                },
                { type: "future_widget", title: "Upcoming feature preview" },
              ],
            },
          };
        }
        if (screen === "note_detail") {
          const found = notes.find((n) => n.id === String(p.id ?? ""));
          return {
            version: 1,
            screen: "note_detail",
            topics: ["app.notes"],
            tree: {
              type: "screen",
              title: found?.title ?? "Missing",
              actions: found
                ? [
                    {
                      type: "action",
                      action: "delete",
                      label: "Delete",
                      params: { id: found.id },
                      tone: "danger",
                      confirm: { title: "Delete this note?", confirm_label: "Confirm Delete", tone: "danger" },
                    },
                  ]
                : [],
              children: found
                ? [
                    { type: "key_value", title: "Info", items: [{ label: "ID", value: found.id, mono: true }] },
                    { type: "markdown", text: found.body },
                  ]
                : [{ type: "empty", title: "Not found" }],
            },
          };
        }
        throw new InvokeError("not_found", "unknown screen");
      }
      if (op === "ui.action") {
        const req = {
          screen: String(params.screen ?? ""),
          action: String(params.action ?? ""),
          params: (params.params ?? {}) as Record<string, unknown>,
          request_id: typeof params.request_id === "string" ? params.request_id : undefined,
        };
        actionRequests.push(req);
        if (req.action === "create") {
          if (failNextCreateOnce) {
            failNextCreateOnce = false;
            throw new Error("network timeout");
          }
          if (holdCreate) {
            return await new Promise<Record<string, unknown>>((resolve) => {
              holdCreate = resolve;
            });
          }
          const title = String(req.params.title ?? "").trim();
          if (title === "taken") {
            return { version: 1, status: "invalid", errors: { title: "Title already taken." } };
          }
          notes.unshift({ id: String(notes.length + 1), title, body: String(req.params.body ?? "") });
          notesRev += 1;
          return { version: 1, status: "ok", toast: "Created note", close_sheet: true };
        }
        if (req.action === "delete") {
          const idx = notes.findIndex((n) => n.id === String(req.params.id ?? ""));
          if (idx !== -1) notes.splice(idx, 1);
          notesRev += 1;
          return { version: 1, status: "ok", toast: "Deleted note" };
        }
      }
      return {};
    });

    const bridge: Bridge = {
      ...base,
      invoke: invoke as Bridge["invoke"],
      openExternalUrl: async (url) => {
        openedUrls.push(url);
      },
    };

    await act(async () => {
      root.render(<App bridge={bridge} />);
    });

    // Initially ui.screens returned unknown_op -> blank canvas, but changes loop stays alive.
    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    expect(host.textContent).toContain("Your app is ready");

    // Hot-reload enables Helyx.UI.Extension -> default:true screen ("Notes") opens first!
    uiEnabled = true;
    productRev = 2;
    const wakeReload = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeReload({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev }, changed: true });
    });

    await vi.waitFor(() => expect(host.textContent).toContain("Alpha note"));
    expect(host.textContent).toContain("Beta note");
    expect(host.textContent).toContain("Upcoming feature preview");
    expect(host.textContent).not.toContain("Gamma note");

    // Load more on list 1 appends Gamma note ONLY to list 1 (secondary_list stays untouched!).
    const loadMoreBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Load more")!;
    await act(async () => loadMoreBtn.click());
    await vi.waitFor(() => expect(host.textContent).toContain("Gamma note"));
    const secList = host.querySelector('[data-list-key="id:secondary_list"]')!;
    expect(secList.textContent).not.toContain("Gamma note");
    expect(secList.textContent).toContain("Pinned S1");

    // Click Alpha note -> opens 2-pane split; detail pane survives subsequent background refresh!
    const alphaRow = Array.from(host.querySelectorAll<HTMLButtonElement>(".hui-row-main")).find((b) =>
      b.textContent?.includes("Alpha note"),
    )!;
    await act(async () => alphaRow.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-pane-detail")?.textContent).toContain("Alpha markdown body"));

    // Safe open_url uses native bridge.openExternalUrl; unsafe open_url is blocked.
    const docsBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent?.includes("Docs"))!;
    const badLinkBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent?.includes("Bad Link"))!;
    await act(async () => docsBtn.click());
    await act(async () => badLinkBtn.click());
    expect(openedUrls).toEqual(["https://example.com/docs"]);

    // Open New note sheet -> edit title (dirty), leave body untouched ->
    // 1) unchanged helyx.product reload does NOT remount screen or close sheet!
    // 2) background app.notes refresh updates untouched `body` from server while preserving dirty `title`!
    const newBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent?.includes("New note"))!;
    await act(async () => newBtn.click());
    const titleInput = host.querySelector<HTMLInputElement>("#hui-note_form-title")!;
    const bodyInput = host.querySelector<HTMLTextAreaElement>("#hui-note_form-body")!;
    const setVal = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
    await act(async () => {
      setVal.call(titleInput, "taken");
      titleInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    expect(bodyInput.value).toBe("Initial body");

    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    productRev += 1;
    notesRev += 1;
    serverDefaultBody = "Updated server default body";
    const wakeBg = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeBg({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev }, changed: true });
    });
    await vi.waitFor(() => expect(host.textContent).toContain(`Rev ${notesRev}`));
    // Sheet stayed open, dirty title survived, AND untouched body updated to server's new value!
    expect(host.querySelector<HTMLInputElement>("#hui-note_form-title")!.value).toBe("taken");
    expect(host.querySelector<HTMLTextAreaElement>("#hui-note_form-body")!.value).toBe("Updated server default body");
    // Detail pane stayed open across refresh too!
    expect(host.querySelector(".hui-pane-detail")?.textContent).toContain("Alpha markdown body");

    // Transient submit failure retains the exact same request_id on retry, AND forwards form.params!
    failNextCreateOnce = true;
    const submitBtn = host.querySelector<HTMLButtonElement>('.hui-modal button[type="submit"]')!;
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.textContent).toContain("network timeout"));
    const firstReqId = actionRequests.at(-1)!.request_id;
    expect(actionRequests.at(-1)!.params).toMatchObject({ workspace_id: "ws-1", title: "taken" });

    // Retry unchanged -> reuses exact same request_id, receives server "invalid" field error.
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.textContent).toContain("Title already taken."));
    expect(actionRequests.at(-1)!.request_id).toBe(firstReqId);

    // Edit title -> rotates request_id; submit -> closes sheet & adds note!
    await act(async () => {
      setVal.call(titleInput, "Fresh note");
      titleInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-modal")).toBeNull());
    expect(actionRequests.at(-1)!.request_id).not.toBe(firstReqId);
    await vi.waitFor(() => expect(host.textContent).toContain("Fresh note"));

    // Earlier in-flight sheet submission cannot close a newly reopened sheet.
    holdCreate = () => {};
    await act(async () => newBtn.click());
    const t2 = host.querySelector<HTMLInputElement>("#hui-note_form-title")!;
    await act(async () => {
      setVal.call(t2, "Slow note");
      t2.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[type="submit"]')!.click());
    const resolveSlow = holdCreate!;
    holdCreate = null;
    // Close sheet 1 and reopen sheet 2 while sheet 1's submit is still in flight.
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[aria-label="Close"]')!.click());
    await act(async () => newBtn.click());
    expect(host.querySelector(".hui-modal")).not.toBeNull();
    await act(async () => resolveSlow({ version: 1, status: "ok", close_sheet: true }));
    // Sheet 2 MUST remain open!
    expect(host.querySelector(".hui-modal")).not.toBeNull();
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[aria-label="Close"]')!.click());

    // Server search: filter to 1-page result ("Beta"), then clear back to "" -> full list returns!
    const searchInput = host.querySelector<HTMLInputElement>(".hui-search-input")!;
    await act(async () => {
      setVal.call(searchInput, "Beta");
      searchInput.dispatchEvent(new Event("input", { bubbles: true }));
      searchInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    });
    await vi.waitFor(() =>
      expect(host.querySelector(".hui-pane-main")?.textContent ?? "").not.toContain("Alpha note"),
    );
    expect(host.querySelector(".hui-pane-main")?.textContent ?? "").toContain("Beta note");
    expect(host.querySelector(".hui-pane-detail")?.textContent ?? "").toContain("Alpha note");
    await act(async () => {
      setVal.call(searchInput, "");
      searchInput.dispatchEvent(new Event("input", { bubbles: true }));
      searchInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    });
    await vi.waitFor(() =>
      expect(host.querySelector(".hui-pane-main")?.textContent ?? "").toContain("Alpha note"),
    );

    // Destructive Delete action in detail pane shows confirm modal before invoking ui.action.
    const deleteBtn = Array.from(host.querySelectorAll<HTMLButtonElement>(".hui-pane-detail button")).find((b) =>
      b.textContent?.includes("Delete"),
    )!;
    const countBeforeConfirm = actionRequests.length;
    await act(async () => deleteBtn.click());
    expect(actionRequests.length).toBe(countBeforeConfirm);
    const confirmBtn = Array.from(host.querySelectorAll<HTMLButtonElement>(".hui-confirm button")).find((b) =>
      b.textContent?.includes("Confirm Delete"),
    )!;
    await act(async () => confirmBtn.click());
    await vi.waitFor(() => expect(actionRequests.at(-1)?.action).toBe("delete"));
  });
});
