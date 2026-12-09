import { describe, expect, it } from "vitest";
import { inboxSections } from "../lib/inbox";
import type { Thread } from "../lib/types";

const t = (session: string, inbox: Partial<Thread["inbox"]>, active_at = 0): Thread => ({
  session,
  title: session,
  project: null,
  cwd: "/p",
  branch: null,
  worktree: false,
  model: "m",
  status: "idle",
  active_at,
  dirty: 0,
  inbox: { pinned: false, snoozed_until: null, settled_at: null, archived_at: null, state: "active", unread: false, ...inbox },
});

describe("inboxSections", () => {
  it("puts waiting first even when pinned, and hides archived and snoozed threads", () => {
    const s = inboxSections(
      [
        t("waiting-pinned", { state: "waiting", pinned: true }),
        t("pinned", { pinned: true }),
        t("active", {}, 5),
        t("working", { state: "working" }, 9),
        t("settled", { state: "settled" }),
        t("archived", { state: "archived" }),
        t("snoozed", { snoozed_until: 2_000 }),
        t("woke", { snoozed_until: 500 }),
      ],
      1_000,
    );
    expect(s.waiting.map((x) => x.session)).toEqual(["waiting-pinned"]);
    expect(s.pinned.map((x) => x.session)).toEqual(["pinned"]);
    expect(s.active.map((x) => x.session)).toEqual(["working", "active", "woke"]);
    expect(s.settled.map((x) => x.session)).toEqual(["settled"]);
  });
});
