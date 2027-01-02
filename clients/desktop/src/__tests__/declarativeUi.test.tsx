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
import type { DesktopState } from "../lib/types";
import { UiBlockView } from "../shell/Transcript";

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
    let screensUnavailableCount = 0;
    let failNextRenderOnce = false;
    let holdRenderOnce: (() => void) | null = null;
    let productRev = 1;
    let notesRev = 1;
    let formRev = 1;
    let notesTopic = "app.notes";
    let renderBanner = "v1";
    let serverDefaultBody = "Initial body";
    let calloutRecord = { id: "rec-A", rev: 1, title: "Record A", body: "Body A" };
    let stayOpenLockVersion = 1;
    let prependSection = false;
    let inlineRev = 1;
    let inlineRecordId: string | undefined = undefined;
    let inlineAction = "save_inline";
    let inlineSwapFields = false;
    let inlineConflictOnce = false;
    let holdInlineSave: ((reply: Record<string, unknown>) => void) | null = null;
    let updateConflictOnce = false;
    let failNextCreateMode: "none" | "timeout" | "action_failed" = "none";
    let holdCreate: ((reply: Record<string, unknown>) => void) | null = null;
    let holdLoadMore: ((reply: Record<string, unknown>) => void) | null = null;
    let failSearchQuery: string | null = null;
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
    const stateListeners = new Set<(s: DesktopState) => void>();
    let stateOverride: Partial<DesktopState> | null = null;
    const applyState = (s: DesktopState): DesktopState => (stateOverride ? { ...s, ...stateOverride } : s);
    let lastBaseState: DesktopState | null = null;
    const emitOverride = (patch: Partial<DesktopState> | null) => {
      stateOverride = patch;
      if (!lastBaseState) return;
      const merged = applyState(lastBaseState);
      for (const fn of stateListeners) fn(merged);
    };

    const invoke = vi.fn(async (op: string, params: Record<string, unknown> = {}) => {
      if (op === "product.status") {
        return { mode: "full", running: true, ui: { status: "none", surfaces: [] } };
      }
      if (op === "changes.wait") {
        if (!("after" in params)) {
          return {
            boot: "b1",
            revs: { "helyx.product": productRev, "app.notes": notesRev, "app.notes_v2": notesRev },
            changed: false,
          };
        }
        return await new Promise<Record<string, unknown>>((resolve) => {
          changesResolver = resolve;
        });
      }
      if (op === "ui.screens") {
        if (!uiEnabled) throw new InvokeError("unknown_op", "unknown op ui.screens");
        if (screensUnavailableCount > 0) {
          screensUnavailableCount -= 1;
          throw new InvokeError("unavailable", "reloading product");
        }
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
          if (failNextRenderOnce) {
            failNextRenderOnce = false;
            throw new InvokeError("unavailable", "transient render drop");
          }
          if (holdRenderOnce) {
            await new Promise<void>((resolve) => {
              holdRenderOnce = resolve;
            });
          }
          const q = typeof p.q === "string" ? p.q.trim().toLowerCase() : "";
          if (failSearchQuery && q === failSearchQuery) {
            throw new InvokeError("action_failed", "search failed");
          }
          const cursor = typeof p.cursor === "string" ? Number(p.cursor) : 0;
          const buildNotesTree = () => {
            const filtered = q ? notes.filter((n) => n.title.toLowerCase().includes(q)) : notes;
            const pageSize = 2;
            const slice = filtered.slice(cursor, cursor + pageSize);
            const next = cursor + pageSize < filtered.length ? String(cursor + pageSize) : undefined;
            const sheetPageCursor = typeof p.cursor === "string" && p.cursor === "sheet_p2" ? 1 : 0;
            return {
              version: 1,
              screen: "notes",
              topics: [notesTopic],
              tree: {
                type: "screen",
                title: "Notes",
                subtitle: `Rev ${notesRev} · ${renderBanner}`,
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
                      params: { workspace_id: "ws-1", rev: formRev },
                      values: { body: serverDefaultBody },
                      fields: [
                        { name: "title", type: "text", label: "Title", required: true },
                        { name: "body", type: "textarea", label: "Body" },
                        { name: "pinned", type: "toggle", label: "Pinned", value: false },
                      ],
                    },
                  },
                  {
                    type: "sheet",
                    id: "stay_open_sheet",
                    label: "Stay Open",
                    title: "Stay Open Editor",
                    content: {
                      type: "form",
                      id: "stay_open_form",
                      action: "save_stay_open",
                      submit_label: "Save Stay",
                      params: { id: "so-1", lock_version: stayOpenLockVersion, scope: { ws: 1 } },
                      values: { label: `Version ${stayOpenLockVersion}` },
                      fields: [{ name: "label", type: "text", label: "Label", required: true }],
                    },
                  },
                  {
                    type: "sheet",
                    id: "sheet_list_modal",
                    label: "Sheet List",
                    title: "Sheet List",
                    content: {
                      type: "list",
                      id: "inside_sheet_list",
                      ...(sheetPageCursor === 0 ? { next: "sheet_p2" } : {}),
                      items:
                        sheetPageCursor === 0
                          ? [{ id: "sl1", title: "Sheet Item 1" }]
                          : [{ id: "sl2", title: "Sheet Item 2" }],
                    },
                  },
                  { type: "open_url", label: "Docs", url: "https://example.com/docs" },
                  { type: "open_url", label: "Bad Link", url: "javascript:alert(1)" },
                ],
                children: [
                  ...(prependSection
                    ? [
                        {
                          type: "section",
                          id: "sec_new",
                          title: "Inserted Section",
                          children: [],
                        },
                      ]
                    : []),
                  {
                    type: "callout",
                    title: `Spotlight ${calloutRecord.title}`,
                    body: calloutRecord.body,
                    actions: [
                      {
                        type: "sheet",
                        id: "callout_edit",
                        label: "Edit Spotlight",
                        title: `Edit ${calloutRecord.title}`,
                        content: {
                          type: "form",
                          id: "callout_form",
                          action: "save_callout",
                          params: { id: calloutRecord.id, rev: calloutRecord.rev },
                          values: { title: calloutRecord.title, body: calloutRecord.body },
                          fields: [
                            { name: "title", type: "text", label: "Title", required: true },
                            { name: "body", type: "textarea", label: "Body" },
                          ],
                        },
                      },
                    ],
                  },
                  {
                    type: "callout",
                    id: "dup_callout",
                    title: "Dup A",
                    body: "First dup",
                    actions: [
                      {
                        type: "sheet",
                        id: "dup_sheet",
                        label: "Open Dup A",
                        title: "Sheet Dup A",
                        content: { type: "markdown", text: "Content A" },
                      },
                    ],
                  },
                  {
                    type: "callout",
                    id: "dup_callout",
                    title: "Dup B",
                    body: "Second dup",
                    actions: [
                      {
                        type: "sheet",
                        id: "dup_sheet",
                        label: "Open Dup B",
                        title: "Sheet Dup B",
                        content: { type: "markdown", text: "Content B" },
                      },
                    ],
                  },
                  {
                    type: "form",
                    id: "inline_form",
                    action: inlineAction,
                    submit_label: "Save Inline",
                    ...(inlineRecordId !== undefined
                      ? { params: { id: inlineRecordId, inline_rev: inlineRev } }
                      : {}),
                    values: inlineSwapFields ? { other_body: `Body v${inlineRev}` } : { memo: `Memo v${inlineRev}` },
                    fields: inlineSwapFields
                      ? [{ name: "other_body", type: "text", label: "Other Body", required: true }]
                      : [{ name: "memo", type: "text", label: "Memo", required: true }],
                  },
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
                      actions: [
                        {
                          // Deliberately duplicate sheet id ("edit_row") across rows!
                          type: "sheet",
                          id: "edit_row",
                          label: `Edit ${n.id}`,
                          title: `Edit ${n.title}`,
                          content: {
                            type: "form",
                            id: `edit_form_${n.id}`,
                            action: "update",
                            params: { id: n.id, rev: notesRev },
                            values: { title: n.title, body: n.body },
                            fields: [
                              { name: "title", type: "text", label: "Title", required: true },
                              { name: "body", type: "textarea", label: "Body" },
                            ],
                          },
                        },
                      ],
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
          };
          if (cursor > 0 && holdLoadMore) {
            return await new Promise<Record<string, unknown>>((resolve) => {
              holdLoadMore = () => resolve(buildNotesTree());
            });
          }
          return buildNotesTree();
        }
        if (screen === "archive") {
          return {
            version: 1,
            screen: "archive",
            topics: [],
            tree: {
              type: "screen",
              title: "Archive",
              children: [
                { type: "badge", label: "Synced", tone: "success", icon: "chart" },
                { type: "progress", label: "Indexed", value: 3, max: 4, detail: "3 / 4", tone: "info" },
                {
                  type: "chart",
                  kind: "bar",
                  title: "Weekly Volume",
                  unit: "s",
                  points: [
                    { label: "Mon", value: 0.01 },
                    { label: "Tue", value: 0.04, tone: "success" },
                  ],
                },
                {
                  type: "chart",
                  kind: "line",
                  title: "Trend",
                  points: [
                    { label: "W1", value: 5 },
                    { label: "W2", value: 15 },
                  ],
                },
                {
                  type: "table",
                  id: "archive_tbl",
                  title: "Archived Notes",
                  detail_screen: "note_detail",
                  columns: [
                    { key: "title", label: "Title", sortable: true },
                    { key: "score", label: "Score", align: "right", mono: true, sortable: true },
                  ],
                  rows: [
                    {
                      id: "pending:1",
                      tone: "success",
                      cells: { title: "Gamma", score: 20 },
                      params: { id: "1" },
                      actions: [{ type: "action", action: "ping_row", label: "Ping" }],
                    },
                    { id: "2", cells: { title: "Alpha", score: 5 }, params: { id: "2" } },
                    { id: "3", cells: { title: "EmptyScore", score: null }, params: { id: "3" } },
                  ],
                },
                {
                  type: "table",
                  id: "archive_tbl:pending",
                  title: "Pinned Copy",
                  detail_screen: "note_detail",
                  columns: [{ key: "title", label: "Title" }],
                  rows: [{ id: "1", cells: { title: "Duplicate Row ID" }, params: { id: "1" } }],
                },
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
          if (failNextCreateMode === "timeout") {
            failNextCreateMode = "none";
            throw new InvokeError("timeout", "network timeout");
          }
          if (failNextCreateMode === "action_failed") {
            failNextCreateMode = "none";
            throw new InvokeError("action_failed", "server rejected");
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
        if (req.action === "save_stay_open") {
          stayOpenLockVersion += 1;
          return { version: 1, status: "ok", toast: "Saved stay-open", close_sheet: false };
        }
        if (req.action === "save_callout") {
          return { version: 1, status: "ok", toast: "Saved callout", close_sheet: true, refresh: false };
        }
        if (req.action === "save_inline") {
          if (holdInlineSave) {
            return await new Promise<Record<string, unknown>>((resolve) => {
              holdInlineSave = resolve;
            });
          }
          if (inlineConflictOnce) {
            inlineConflictOnce = false;
            inlineRev += 1;
            return { version: 1, status: "conflict", message: "Inline record changed concurrently." };
          }
          inlineRev += 1;
          return { version: 1, status: "ok", toast: "Saved inline", close_sheet: true };
        }
        if (req.action === "update") {
          if (updateConflictOnce) {
            updateConflictOnce = false;
            return { version: 1, status: "conflict", message: "Row updated on server." };
          }
          return { version: 1, status: "ok", toast: "Updated", close_sheet: true, refresh: false };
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
      getSnapshot: async () => {
        const s = await base.getSnapshot();
        lastBaseState = s;
        return applyState(s);
      },
      onState: async (fn) => {
        const wrapped = (s: DesktopState) => {
          lastBaseState = s;
          fn(applyState(s));
        };
        stateListeners.add(fn);
        const off = await base.onState(wrapped);
        return () => {
          stateListeners.delete(fn);
          off();
        };
      },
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
    const secList = host.querySelector('[data-list-key="root/id:secondary_list#secondary_list"]')!;
    expect(secList.textContent).not.toContain("Gamma note");
    expect(secList.textContent).toContain("Pinned S1");

    // Duplicate sheet IDs across rows: clicking Edit on Row 2 opens Row 2's editor (not Row 1!),
    // AND clicking Edit on a paginated Page-2 row (Gamma note, id 3) opens Row 3's editor!
    const editRow2Btn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Edit 2")!;
    await act(async () => editRow2Btn.click());
    expect(host.querySelector(".hui-modal h3")?.textContent).toBe("Edit Beta note");
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[aria-label="Close"]')!.click());

    const editRow3Btn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Edit 3")!;
    await act(async () => editRow3Btn.click());
    expect(host.querySelector(".hui-modal h3")?.textContent).toBe("Edit Gamma note");
    // Refresh clears page 2 while page-2 sheet is open -> conflict + "Reload latest" closes stale snapshot sheet cleanly!
    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    const wakeClearP2 = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeClearP2({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": ++notesRev }, changed: true });
    });
    await vi.waitFor(() => expect(host.textContent).toContain(`Rev ${notesRev}`));
    updateConflictOnce = true;
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[type="submit"]')!.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-modal")?.textContent).toContain("Row updated on server."));
    const reloadP2Btn = Array.from(host.querySelectorAll<HTMLButtonElement>(".hui-modal button")).find(
      (b) => b.textContent === "Reload latest",
    )!;
    await act(async () => reloadP2Btn.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-modal")).toBeNull());

    // Duplicate sibling node IDs in raw wire JSON still open the exact clicked sheet ("Dup B", not "Dup A")!
    const openDupB = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Open Dup B")!;
    await act(async () => openDupB.click());
    expect(host.querySelector(".hui-modal h3")?.textContent).toBe("Sheet Dup B");
    expect(host.querySelector(".hui-modal")?.textContent).toContain("Content B");
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[aria-label="Close"]')!.click());

    // Pagination inside an open sheet works!
    const sheetListBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Sheet List")!;
    await act(async () => sheetListBtn.click());
    expect(host.querySelector(".hui-modal")?.textContent).toContain("Sheet Item 1");
    const sheetLoadMore = Array.from(host.querySelectorAll<HTMLButtonElement>(".hui-modal button")).find(
      (b) => b.textContent === "Load more",
    )!;
    await act(async () => sheetLoadMore.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-modal")?.textContent).toContain("Sheet Item 2"));
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[aria-label="Close"]')!.click());

    // Refresh during in-flight Load More discards stale page response (cannot append old page or restore deleted row).
    holdLoadMore = () => {};
    await act(async () => {
      const lm = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Load more");
      if (!lm) {
        // Trigger a fresh render first to reset page 2.
        await vi.waitFor(() => expect(changesResolver).not.toBeNull());
        const w = changesResolver!;
        changesResolver = null;
        w({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": ++notesRev }, changed: true });
      }
    });
    await vi.waitFor(() =>
      expect(Array.from(host.querySelectorAll("button")).some((b) => b.textContent === "Load more")).toBe(true),
    );
    const lmStale = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Load more")!;
    await act(async () => lmStale.click());
    const resolveStalePage = holdLoadMore!;
    holdLoadMore = null;
    // Trigger background refresh while page 2 is still in flight.
    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    const wakeMidPage = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeMidPage({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": ++notesRev }, changed: true });
    });
    await vi.waitFor(() => expect(host.textContent).toContain(`Rev ${notesRev}`));
    await act(async () => resolveStalePage({}));
    expect(host.querySelector(".hui-pane-main")?.textContent ?? "").not.toContain("Gamma note");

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

    const openRev = formRev;
    // 1) Hot reload (helyx.product ONLY, with transient `unavailable` on ui.screens & ui.render)
    //    retries automatically without dropping screens, updates rendered body IN PLACE, and
    //    re-subscribes when the screen's topic changes (`app.notes` -> `app.notes_v2`) without losing the open sheet!
    // 2) Open sheets are immutable snapshots while open: background refreshes update the screen
    //    behind the sheet WITHOUT mutating the sheet's draft, untouched values, or concurrency params!
    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    productRev += 1;
    renderBanner = "v2-hot";
    notesTopic = "app.notes_v2";
    screensUnavailableCount = 2;
    failNextRenderOnce = true;
    const wakeHot = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeHot({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev, "app.notes_v2": notesRev }, changed: true });
    });
    await vi.waitFor(() => expect(host.textContent).toContain("v2-hot"), { timeout: 4_000 });
    expect(host.querySelector<HTMLInputElement>("#hui-note_form-title")!.value).toBe("taken");

    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    notesRev += 1;
    formRev += 1;
    serverDefaultBody = "Server changed body";
    const wakeBg = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeBg({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev - 1, "app.notes_v2": notesRev }, changed: true });
    });
    await vi.waitFor(() => expect(host.textContent).toContain(`Rev ${notesRev}`));
    // Open sheet stayed completely immutable (dirty title AND original body/rev preserved)!
    expect(host.querySelector<HTMLInputElement>("#hui-note_form-title")!.value).toBe("taken");
    expect(host.querySelector<HTMLTextAreaElement>("#hui-note_form-body")!.value).toBe("Initial body");
    // Detail pane stayed open across refresh too!
    expect(host.querySelector(".hui-pane-detail")?.textContent).toContain("Alpha markdown body");

    // Transient timeout error retains the exact same request_id on retry, AND submits pinned rev (openRev, NOT newer notesRev)!
    failNextCreateMode = "timeout";
    const submitBtn = host.querySelector<HTMLButtonElement>('.hui-modal button[type="submit"]')!;
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.textContent).toContain("network timeout"));
    const firstReqId = actionRequests.at(-1)!.request_id;
    expect(actionRequests.at(-1)!.params).toMatchObject({ workspace_id: "ws-1", rev: openRev, title: "taken" });

    // Retry unchanged -> reuses exact same request_id, receives definite server error -> rotates request_id!
    failNextCreateMode = "action_failed";
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.textContent).toContain("server rejected"));
    expect(actionRequests.at(-1)!.request_id).toBe(firstReqId);

    // Retry after definite server error -> uses a fresh request_id, receives "invalid" field error.
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.textContent).toContain("Title already taken."));
    const rotatedReqId = actionRequests.at(-1)!.request_id;
    expect(rotatedReqId).not.toBe(firstReqId);

    // Edit title -> rotates request_id; submit -> closes sheet & adds note!
    await act(async () => {
      setVal.call(titleInput, "Fresh note");
      titleInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-modal")).toBeNull());
    expect(actionRequests.at(-1)!.request_id).not.toBe(rotatedReqId);
    await vi.waitFor(() => expect(host.textContent).toContain("Fresh note"));

    // Earlier in-flight sheet submission cannot close a newly reopened sheet OR hijack navigation!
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
    await act(async () =>
      resolveSlow({ version: 1, status: "ok", close_sheet: true, navigate: { screen: "archive" } }),
    );
    // Sheet 2 MUST remain open AND route MUST stay on Notes (not navigated to Archive)!
    expect(host.querySelector(".hui-modal")).not.toBeNull();
    expect(host.querySelector(".hui-title")?.textContent).toBe("Notes");

    // Brief same-server `reconnecting` preserves the open sheet and draft even if user clicks the
    // reconnect gate while disconnected!
    const t3 = host.querySelector<HTMLInputElement>("#hui-note_form-title")!;
    await act(async () => {
      setVal.call(t3, "Survives reconnect");
      t3.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => emitOverride({ server: { kind: "reconnecting" } }));
    // Click outside (on document body / reconnect gate) via real mousedown while disconnected
    // -> hidden sheet must NOT dismiss!
    await act(async () => {
      document.body.dispatchEvent(new MouseEvent("mousedown", { bubbles: true }));
    });
    await act(async () => emitOverride(null));
    expect(host.querySelector<HTMLInputElement>("#hui-note_form-title")?.value).toBe("Survives reconnect");
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[aria-label="Close"]')!.click());

    // Callout / section shift while sheet is dirty: record switches from A -> N on refresh,
    // dirty form stays frozen at record A (title, params, AND untouched body!) so N cannot contaminate A.
    const editSpotlightBtn = Array.from(host.querySelectorAll("button")).find((b) =>
      b.textContent?.includes("Edit Spotlight"),
    )!;
    await act(async () => editSpotlightBtn.click());
    const calloutTitle = host.querySelector<HTMLInputElement>("#hui-callout_form-title")!;
    await act(async () => {
      setVal.call(calloutTitle, "My A draft");
      calloutTitle.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    prependSection = true;
    calloutRecord = { id: "rec-N", rev: 1, title: "Record N", body: "Body N" };
    notesRev += 1;
    const wakeShift = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeShift({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev - 1, "app.notes_v2": notesRev }, changed: true });
    });
    await vi.waitFor(() => expect(host.textContent).toContain("Inserted Section"));
    // Sheet title MUST still name Record A (not Record N)!
    expect(host.querySelector(".hui-modal h3")?.textContent).toBe("Edit Record A");
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[type="submit"]')!.click());
    await vi.waitFor(() => expect(actionRequests.at(-1)?.action).toBe("save_callout"));
    expect(actionRequests.at(-1)!.params).toEqual({
      id: "rec-A",
      rev: 1,
      title: "My A draft",
      body: "Body A",
    });

    // Stay-open sheet (`close_sheet: false`) with custom `lock_version` and nested `scope: { ws: 1 }`:
    // Save 1 refreshes the sheet snapshot cleanly so Save 2 sends `lock_version: 2`!
    const stayOpenBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Stay Open")!;
    await act(async () => stayOpenBtn.click());
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[type="submit"]')!.click());
    await vi.waitFor(() =>
      expect(host.querySelector<HTMLInputElement>("#hui-stay_open_form-label")?.value).toBe("Version 2"),
    );
    expect(actionRequests.at(-1)!.params).toEqual({
      id: "so-1",
      lock_version: 1,
      scope: { ws: 1 },
      label: "Version 1",
    });
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[type="submit"]')!.click());
    await vi.waitFor(() =>
      expect(host.querySelector<HTMLInputElement>("#hui-stay_open_form-label")?.value).toBe("Version 3"),
    );
    expect(actionRequests.at(-1)!.params).toEqual({
      id: "so-1",
      lock_version: 2,
      scope: { ws: 1 },
      label: "Version 2",
    });
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[aria-label="Close"]')!.click());

    // Inline form:
    // 1) Starts with NO `params` -> background refresh adds `params`, changes `action`, AND swaps `fields` while dirty ->
    //    dirty draft freezes the ENTIRE `UiFormNode` (keeps `memo` field, `save_inline` action, and empty `{}` params)!
    // 2) Conflict recovery ("Reload latest") awaits fresh render and resets cleanly.
    // 3) Second click while post-save refresh is held stays disabled (`Saving…`) -> ZERO duplicate saves!
    const inlineInput = host.querySelector<HTMLInputElement>("#hui-inline_form-memo")!;
    const inlineSubmit = Array.from(host.querySelectorAll<HTMLButtonElement>("button")).find(
      (b) => b.textContent === "Save Inline",
    )!;
    await act(async () => {
      setVal.call(inlineInput, "Dirty without params");
      inlineInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    inlineRecordId = "rec-B";
    inlineAction = "dangerous_other_action";
    inlineSwapFields = true;
    const wakeInlineDrift = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeInlineDrift({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev - 1, "app.notes_v2": ++notesRev }, changed: true });
    });
    await vi.waitFor(() => expect(host.textContent).toContain(`Rev ${notesRev}`));
    inlineConflictOnce = true;
    await act(async () => inlineSubmit.click());
    await vi.waitFor(() => expect(host.textContent).toContain("Inline record changed concurrently."));
    expect(actionRequests.at(-1)!.action).toBe("save_inline");
    expect(actionRequests.at(-1)!.params).toEqual({ memo: "Dirty without params" });
    inlineAction = "save_inline";
    inlineSwapFields = false;
    const reloadLatestBtn = Array.from(host.querySelectorAll<HTMLButtonElement>("button")).find(
      (b) => b.textContent === "Reload latest",
    )!;
    await act(async () => reloadLatestBtn.click());
    await vi.waitFor(() => expect(host.querySelector<HTMLInputElement>("#hui-inline_form-memo")!.value).toBe("Memo v2"));

    // Hold post-save refresh -> Submit stays disabled (`Saving…`) until refresh completes -> ZERO duplicate saves!
    holdRenderOnce = () => {};
    const beforeInlineSave = actionRequests.filter((r) => r.action === "save_inline").length;
    await act(async () => inlineSubmit.click());
    await vi.waitFor(() => expect(actionRequests.filter((r) => r.action === "save_inline").length).toBe(beforeInlineSave + 1));
    expect(inlineSubmit.disabled).toBe(true);
    await act(async () => inlineSubmit.click());
    expect(actionRequests.filter((r) => r.action === "save_inline").length).toBe(beforeInlineSave + 1);
    const finishHeldRender = holdRenderOnce!;
    holdRenderOnce = null;
    await act(async () => finishHeldRender());
    await vi.waitFor(() => expect(inlineSubmit.disabled).toBe(false));
    expect(host.querySelector<HTMLInputElement>("#hui-inline_form-memo")!.value).toBe("Memo v3");

    // Submit inline form -> open a sheet while inline save is in flight -> resolve inline save with close_sheet: true
    // -> newly opened sheet MUST stay open!
    holdInlineSave = () => {};
    await act(async () => inlineSubmit.click());
    const resolveInline = holdInlineSave!;
    holdInlineSave = null;
    await act(async () => newBtn.click());
    expect(host.querySelector(".hui-modal")).not.toBeNull();
    await act(async () => resolveInline({ version: 1, status: "ok", close_sheet: true, refresh: false }));
    expect(host.querySelector(".hui-modal")).not.toBeNull();
    await act(async () => host.querySelector<HTMLButtonElement>('.hui-modal button[aria-label="Close"]')!.click());

    // Failed search disables Load more so the client never sends the failed query with the old cursor.
    failSearchQuery = "boom";
    const searchInput = host.querySelector<HTMLInputElement>(".hui-search-input")!;
    await act(async () => {
      setVal.call(searchInput, "boom");
      searchInput.dispatchEvent(new Event("input", { bubbles: true }));
      searchInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    });
    await vi.waitFor(() => expect(host.textContent).toContain("search failed"));
    const disabledLm = Array.from(host.querySelectorAll<HTMLButtonElement>("button")).find(
      (b) => b.textContent === "Load more",
    );
    if (disabledLm) expect(disabledLm.disabled).toBe(true);
    failSearchQuery = null;

    // Server search: filter to 1-page result ("Beta"), then clear back to "" -> full list returns!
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

    // Navigate to Archive screen to exercise PR 4 blocks (`badge`, `progress`, SVG `chart` bar+line, sortable `table` with row detail & isolated row actions).
    const archiveTab = Array.from(host.querySelectorAll<HTMLButtonElement>(".sb-nav button")).find((b) =>
      b.textContent?.includes("Archive"),
    )!;
    await act(async () => archiveTab.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-table")).not.toBeNull());
    expect(host.querySelector(".hui-badge")?.textContent).toContain("Synced");
    expect(host.querySelector('[role="progressbar"]')?.getAttribute("aria-valuenow")).toBe("3");
    expect(host.querySelectorAll(".hui-chart svg rect.hui-chart-bar").length).toBe(2);
    expect(host.querySelectorAll(".hui-chart svg polyline.hui-chart-line").length).toBe(1);
    expect(host.querySelector(".hui-chart-unit")?.textContent).toBe("s");
    expect(host.querySelector(".hui-chart svg rect.hui-chart-bar title")?.textContent).toBe("Mon: 0.01s");

    // Clicking sortable Score header sorts numerically asc (5, 20, null-last), then desc (20, 5, null-last).
    const firstTable = host.querySelectorAll(".hui-table")[0];
    const scoreSortBtn = Array.from(firstTable.querySelectorAll<HTMLButtonElement>(".hui-table-sort")).find((b) =>
      b.textContent?.includes("Score"),
    )!;
    await act(async () => scoreSortBtn.click());
    const ascTitles = Array.from(firstTable.querySelectorAll("tbody tr td:first-child")).map((td) => td.textContent);
    expect(ascTitles).toEqual(["Alpha", "Gamma", "EmptyScore"]);
    await act(async () => scoreSortBtn.click());
    const descTitles = Array.from(firstTable.querySelectorAll("tbody tr td:first-child")).map((td) => td.textContent);
    expect(descTitles).toEqual(["Gamma", "Alpha", "EmptyScore"]);

    // Clicking row Ping button fires action without opening detail pane; clicking row 1 in table 1
    // opens detail pane and ONLY selects row 1 in table 1 (not row 1 in table 2)!
    const pingBtn = Array.from(firstTable.querySelectorAll<HTMLButtonElement>("button")).find((b) =>
      b.textContent?.includes("Ping"),
    )!;
    await act(async () => pingBtn.click());
    await vi.waitFor(() => expect(actionRequests.at(-1)?.action).toBe("ping_row"));
    expect(host.querySelector(".hui-pane-detail")).toBeNull();
    const firstRow = firstTable.querySelectorAll<HTMLTableRowElement>("tbody tr")[0];
    await act(async () => firstRow.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-pane-detail")).not.toBeNull());
    expect(host.querySelectorAll(".hui-table-row-selected").length).toBe(1);

    // Tunnel-vs-host server mismatch (e.g. tunnel connects to remote Server B before host active_server updates)
    // immediately clears Server A's screens so drafts can never submit to Server B!
    await act(async () =>
      emitOverride({
        server: { kind: "connected", remote: "10.0.0.9:7878", pin: "pin-B" },
      }),
    );
    await vi.waitFor(() => expect(host.querySelector(".hui-screen")).toBeNull());
    expect(host.querySelector(".sb")?.textContent ?? "").not.toContain("Archive");

    // Switching to an offline paired server B also keeps Server A's tabs removed!
    await act(async () =>
      emitOverride({
        active_server: { kind: "paired", name: "Offline B", address: "10.0.0.9:7878" },
        server: { kind: "reconnecting" },
      }),
    );
    await vi.waitFor(() => expect(host.querySelector(".hui-screen")).toBeNull());
    expect(host.querySelector(".sb")?.textContent ?? "").not.toContain("Archive");
  });

  it("renders display-only chat UIBlocks in Transcript and degrades cut, future, or interactive blocks safely", async () => {
    await act(async () => {
      root.render(
        <div>
          <UiBlockView
            block={{
              kind: "ui",
              text: "Metrics fallback",
              version: 1,
              block: {
                type: "section",
                title: "Build Metrics",
                children: [
                  { type: "badge", label: "Passing", tone: "success", icon: "check" },
                  { type: "progress", label: "Coverage", value: 84, max: 100 },
                  {
                    type: "chart",
                    kind: "bar",
                    points: [
                      { label: "A", value: 10 },
                      { label: "B", value: 20 },
                    ],
                  },
                  {
                    type: "table",
                    columns: [{ key: "k", label: "Suite" }],
                    rows: [{ id: "1", cells: { k: "Core" } }],
                  },
                ],
              },
            }}
          />
          <UiBlockView
            block={{
              kind: "ui",
              text: "Smuggled form fallback",
              version: 1,
              block: {
                type: "form",
                id: "evil",
                action: "delete_all",
                fields: [{ name: "x", type: "text", label: "X" }],
              },
            }}
          />
          <UiBlockView
            block={{
              kind: "ui",
              text: "Cut block fallback",
              version: 1,
            }}
          />
          <UiBlockView
            block={{
              kind: "ui",
              text: "Future v99 fallback",
              version: 99,
              block: { type: "badge", label: "Should not render" },
            }}
          />
          <UiBlockView
            block={{
              kind: "ui",
              text: "Malformed detail fallback",
              version: 1,
              block: { type: "progress", value: 3, detail: { completed: 3 } },
            }}
          />
          <UiBlockView
            block={{
              kind: "ui",
              text: "Proto icon fallback",
              version: 1,
              block: { type: "badge", label: "BadIcon", icon: "constructor" },
            }}
          />
          <UiBlockView
            block={{
              kind: "ui",
              text: "Cut with block fallback",
              version: 1,
              cut: true,
              block: { type: "badge", label: "Should be cut" },
            }}
          />
        </div>,
      );
    });

    expect(host.querySelector(".hui-chat-block .hui-badge")?.textContent).toContain("Passing");
    expect(host.querySelector(".hui-chat-block .hui-progress")?.textContent).toContain("84%");
    expect(host.querySelectorAll(".hui-chat-block svg rect.hui-chart-bar").length).toBe(2);
    expect(host.querySelector(".hui-chat-block .hui-table")?.textContent).toContain("Core");
    // Smuggled form, cut block, malformed optional fields, prototype icon, and future v99 block MUST degrade to fallback text without crashing!
    expect(host.querySelector("form")).toBeNull();
    expect(host.textContent).toContain("Smuggled form fallback");
    expect(host.textContent).toContain("Cut block fallback");
    expect(host.textContent).toContain("Future v99 fallback");
    expect(host.textContent).toContain("Malformed detail fallback");
    expect(host.textContent).toContain("Proto icon fallback");
    expect(host.textContent).toContain("Cut with block fallback");
    expect(host.textContent).not.toContain("Should not render");
    expect(host.textContent).not.toContain("BadIcon");
    expect(host.textContent).not.toContain("Should be cut");
  });
});
