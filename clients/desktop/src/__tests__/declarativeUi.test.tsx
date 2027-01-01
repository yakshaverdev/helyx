// @vitest-environment happy-dom
// End-to-end Desktop declarative `Helyx.UI` vertical slice tests:
// - Auto-discovery via `ui.screens` surviving `unknown_op` -> `"helyx.product"` hot reload.
// - Notes list with search, pagination ("Load more"), Desktop 2-pane `detail_screen` split,
//   and all core v1 blocks + unknown-node fallback.
// - Sheet form with local validation, server `"invalid"` field errors, dirty-draft preservation
//   across background `changes.wait` refreshes, idempotent `request_id`, confirm dialog, and safe URL guard.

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

  it("discovers screens across unknown_op -> reload, renders 2-pane master-detail, preserves dirty form drafts across refresh, and handles typed outcomes", async () => {
    let uiEnabled = false;
    let productRev = 1;
    let notesRev = 1;
    const notes: Note[] = [
      { id: "1", title: "Alpha note", body: "Alpha markdown body" },
      { id: "2", title: "Beta note", body: "Beta markdown body" },
      { id: "3", title: "Gamma note", body: "Gamma markdown body" },
    ];
    let changesResolver: ((reply: Record<string, unknown>) => void) | null = null;
    const actionRequests: Array<{ screen: string; action: string; params: Record<string, unknown>; request_id?: string }> = [];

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
          const cursor = typeof p.cursor === "string" ? Number(p.cursor) : 0;
          const pageSize = 2;
          const slice = notes.slice(cursor, cursor + pageSize);
          const next = cursor + pageSize < notes.length ? String(cursor + pageSize) : undefined;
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
                    fields: [
                      { name: "title", type: "text", label: "Title", required: true },
                      { name: "body", type: "textarea", label: "Body" },
                      { name: "pinned", type: "toggle", label: "Pinned", value: false },
                    ],
                  },
                },
                { type: "open_url", label: "Bad Link", url: "javascript:alert(1)" },
              ],
              children: [
                { type: "stat", label: "Total", value: String(notes.length), icon: "file" },
                {
                  type: "list",
                  id: "notes_list",
                  searchable: true,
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

    const bridge: Bridge = { ...base, invoke: invoke as Bridge["invoke"] };

    await act(async () => {
      root.render(<App bridge={bridge} />);
    });

    // Initially ui.screens returned unknown_op -> blank canvas, but changes loop stays alive.
    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    expect(host.textContent).toContain("Your app is ready");

    // Hot-reload enables Helyx.UI.Extension -> bumping helyx.product discovers Notes immediately!
    uiEnabled = true;
    productRev = 2;
    const wakeReload = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeReload({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev }, changed: true });
    });

    await vi.waitFor(() => expect(host.textContent).toContain("Alpha note"));
    expect(host.textContent).toContain("Beta note");
    expect(host.textContent).toContain("Upcoming feature preview"); // unknown-node fallback
    expect(host.textContent).not.toContain("Gamma note"); // page 2

    // Load more appends page 2.
    const loadMoreBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent === "Load more")!;
    await act(async () => loadMoreBtn.click());
    await vi.waitFor(() => expect(host.textContent).toContain("Gamma note"));

    // Clicking a row opens Desktop's 2-pane master-detail split on the right.
    const alphaRow = Array.from(host.querySelectorAll<HTMLButtonElement>(".hui-row-main")).find((b) =>
      b.textContent?.includes("Alpha note"),
    )!;
    await act(async () => alphaRow.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-pane-detail")?.textContent).toContain("Alpha markdown body"));

    // Unsafe open_url is blocked with a toast and never opens a window.
    const openSpy = vi.spyOn(window, "open").mockImplementation(() => null);
    const badLinkBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent?.includes("Bad Link"))!;
    await act(async () => badLinkBtn.click());
    expect(openSpy).not.toHaveBeenCalled();
    openSpy.mockRestore();

    // Open New note sheet -> edit draft -> background refresh preserves dirty draft!
    const newBtn = Array.from(host.querySelectorAll("button")).find((b) => b.textContent?.includes("New note"))!;
    await act(async () => newBtn.click());
    const titleInput = host.querySelector<HTMLInputElement>("#hui-note_form-title")!;
    const setVal = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")!.set!;
    await act(async () => {
      setVal.call(titleInput, "taken");
      titleInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    expect(titleInput.value).toBe("taken");

    // Background app.notes change refreshes screen while sheet is open -> dirty input survives!
    await vi.waitFor(() => expect(changesResolver).not.toBeNull());
    notesRev += 1;
    const wakeBg = changesResolver!;
    changesResolver = null;
    await act(async () => {
      wakeBg({ boot: "b1", revs: { "helyx.product": productRev, "app.notes": notesRev }, changed: true });
    });
    await vi.waitFor(() => expect(host.textContent).toContain(`Rev ${notesRev}`));
    expect(host.querySelector<HTMLInputElement>("#hui-note_form-title")!.value).toBe("taken");

    // Submitting "taken" shows server inline field error without closing the sheet.
    const submitBtn = host.querySelector<HTMLButtonElement>('.hui-modal button[type="submit"]')!;
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.textContent).toContain("Title already taken."));
    expect(host.querySelector(".hui-modal")).not.toBeNull();
    expect(actionRequests.at(-1)?.request_id).toMatch(/^ui_/);

    // Fix title and submit -> closes sheet, adds note, refreshes list.
    await act(async () => {
      setVal.call(titleInput, "Fresh note");
      titleInput.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await act(async () => submitBtn.click());
    await vi.waitFor(() => expect(host.querySelector(".hui-modal")).toBeNull());
    await vi.waitFor(() => expect(host.textContent).toContain("Fresh note"));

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
