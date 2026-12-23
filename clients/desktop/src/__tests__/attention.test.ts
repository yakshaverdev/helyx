import { describe, expect, it } from "vitest";
import { attentionOf, formatDuration, hasActivity, relativeTime, sidebarSections, statusWord } from "../lib/attention";
import { NOW, thread } from "./fixtures";

const PROJECTS = [{ id: "p1", name: "helyx" }, { id: "p2", name: "ledger-api" }];
const t = (session: string, extra: Omit<Parameters<typeof thread>[0], "session"> = {}) => thread({ session, ...extra });
const sections = (threads: ReturnType<typeof thread>[], projects = PROJECTS) => sidebarSections(threads, projects, NOW);
const ids = (threads: { session: string }[]) => threads.map((item) => item.session);
const inbox = (unread: boolean) => ({ pinned: false, snoozed_until: null, settled_at: null, archived_at: null, state: "active" as const, unread });

describe("attention and status", () => {
  it("derives attention state, activity filter, and status word from session and unread state", () => {
    for (const [status, want] of [["waiting", "needs"], ["running", "working"], ["idle", "idle"], ["stopped", "idle"]] as const) {
      expect(attentionOf({ status }), `attentionOf(${status})`).toBe(want);
    }
    for (const [status, unread, want] of [["running", false, true], ["waiting", false, true], ["idle", true, true], ["idle", false, false]] as const) {
      expect(hasActivity({ status, inbox: inbox(unread) }), `hasActivity(${status}, unread=${unread})`).toBe(want);
    }
    for (const [status, unread, want] of [["running", true, "Running"], ["waiting", false, "Waiting"], ["idle", true, "Done"], ["stopped", false, null]] as const) {
      expect(statusWord({ status, inbox: inbox(unread) }), `statusWord(${status}, unread=${unread})`).toBe(want);
    }
  });
});

describe("sidebarSections", () => {
  it("groups by project, prioritizes attention over snooze/settled marks, and wakes expired snoozes", () => {
    const basic = sections([t("ask", { project: "p1", status: "waiting" }), t("idle", { project: "p1" }), t("other", { project: "p2" })]);
    expect(ids(basic.groups[0].threads).sort()).toEqual(["ask", "idle"]);
    expect(ids(basic.groups[1].threads)).toEqual(["other"]);
    expect(basic).not.toHaveProperty("needs");

    const marked = sections([
      t("snoozed-ask", { project: "p1", status: "waiting", inbox: { snoozed_until: NOW + 3600 } }),
      t("settled-ask", { project: "p2", status: "waiting", inbox: { state: "settled", settled_at: NOW - 10 } }),
      t("snoozed", { project: "p1", inbox: { snoozed_until: NOW + 3600 } }),
      t("settled", { project: "p2", inbox: { state: "settled", settled_at: NOW - 10 } }),
    ]);
    expect(ids(marked.groups[0].threads)).toEqual(["snoozed-ask"]);
    expect(ids(marked.groups[1].threads)).toEqual(["settled-ask"]);
    expect(ids(marked.snoozed)).toEqual(["snoozed"]);
    expect(ids(marked.settled)).toEqual(["settled"]);

    const expired = sections([t("a", { project: "p1", inbox: { snoozed_until: NOW - 1 } })]);
    expect(expired.snoozed).toEqual([]);
    expect(ids(expired.groups[0].threads)).toEqual(["a"]);
  });

  it("orders by pin then activity, filters archived/subagents, and handles empty or missing projects", () => {
    const ordered = sections([
      t("old-ask", { project: "p1", status: "waiting", active_at: NOW - 900 }),
      t("new", { project: "p1", active_at: NOW - 10 }),
      t("pinned", { project: "p1", active_at: NOW - 9000, inbox: { pinned: true } }),
    ]);
    expect(ids(ordered.groups[0].threads)).toEqual(["pinned", "new", "old-ask"]);

    const filtered = sections([
      t("gone", { project: "p1", inbox: { state: "archived", archived_at: NOW - 5 } }),
      t("child", { project: "p1", status: "waiting", parent: { session: "x", kind: "child" } }),
      t("started", { project: "p1", parent: { session: "x", kind: "thread" } }),
    ]);
    expect(filtered.groups.flatMap((g) => ids(g.threads))).toEqual(["started"]);

    const withEmpty = sections([t("a", { project: "p1" }), t("free")]);
    expect(withEmpty.groups.map((g) => g.project?.name ?? null)).toEqual(["helyx", "ledger-api", null]);
    expect(ids(withEmpty.groups[2].threads)).toEqual(["free"]);

    const noProjects = sections([t("run", { status: "running", active_at: NOW - 5 }), t("idle")], []);
    expect(noProjects.groups.map((g) => g.project)).toEqual([null]);
    expect(ids(noProjects.groups[0].threads)).toEqual(["run", "idle"]);
    expect(sections([], []).groups).toEqual([]);
  });
});

describe("times", () => {
  it("formats short relative times and durations with tabular seconds", () => {
    for (const [delta, want] of [[5, "now"], [180, "3m"], [7200, "2h"], [3 * 86400, "3d"]] as const) {
      expect(relativeTime(NOW - delta, NOW), `relativeTime(-${delta}s)`).toBe(want);
    }
    for (const [ms, want] of [[42_000, "42s"], [125_000, "2m 05s"], [120_000, "2m"]] as const) {
      expect(formatDuration(ms), `formatDuration(${ms})`).toBe(want);
    }
  });
});
