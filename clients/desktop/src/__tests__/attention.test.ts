import { describe, expect, it } from "vitest";
import { attentionOf, formatDuration, hasActivity, relativeTime, sidebarSections, statusWord } from "../lib/attention";
import { NOW, thread } from "./fixtures";

const PROJECTS = [
  { id: "p1", name: "helyx" },
  { id: "p2", name: "ledger-api" },
];
const ids = (threads: { session: string }[]) => threads.map((t) => t.session);

describe("attentionOf", () => {
  it("derives the attention state from the session", () => {
    expect(attentionOf({ status: "waiting" })).toBe("needs");
    expect(attentionOf({ status: "running" })).toBe("working");
    expect(attentionOf({ status: "idle" })).toBe("idle");
    expect(attentionOf({ status: "stopped" })).toBe("idle");
  });
});

describe("sidebarSections", () => {
  it("keeps a thread that needs you in its project group", () => {
    const s = sidebarSections(
      [thread({ session: "ask", project: "p1", status: "waiting" }), thread({ session: "idle", project: "p1" }), thread({ session: "other", project: "p2" })],
      PROJECTS,
      NOW,
    );
    expect(ids(s.groups[0].threads).sort()).toEqual(["ask", "idle"]);
    expect(ids(s.groups[1].threads)).toEqual(["other"]);
    expect(s).not.toHaveProperty("needs");
  });

  it("puts attention before a mark: a snoozed or settled thread that needs you stays in its group", () => {
    const s = sidebarSections(
      [
        thread({ session: "snoozed-ask", project: "p1", status: "waiting", inbox: { snoozed_until: NOW + 3600 } }),
        thread({ session: "settled-ask", project: "p2", status: "waiting", inbox: { state: "settled", settled_at: NOW - 10 } }),
        thread({ session: "snoozed", project: "p1", inbox: { snoozed_until: NOW + 3600 } }),
        thread({ session: "settled", project: "p2", inbox: { state: "settled", settled_at: NOW - 10 } }),
      ],
      PROJECTS,
      NOW,
    );
    expect(ids(s.groups[0].threads)).toEqual(["snoozed-ask"]);
    expect(ids(s.groups[1].threads)).toEqual(["settled-ask"]);
    expect(ids(s.snoozed)).toEqual(["snoozed"]);
    expect(ids(s.settled)).toEqual(["settled"]);
  });

  it("brings a thread back when its snooze ends", () => {
    const s = sidebarSections([thread({ session: "a", project: "p1", inbox: { snoozed_until: NOW - 1 } })], PROJECTS, NOW);
    expect(s.snoozed).toEqual([]);
    expect(ids(s.groups[0].threads)).toEqual(["a"]);
  });

  it("orders a group by pin, then by activity", () => {
    const s = sidebarSections(
      [
        thread({ session: "old-ask", project: "p1", status: "waiting", active_at: NOW - 900 }),
        thread({ session: "new", project: "p1", active_at: NOW - 10 }),
        thread({ session: "pinned", project: "p1", active_at: NOW - 9000, inbox: { pinned: true } }),
      ],
      PROJECTS,
      NOW,
    );
    expect(ids(s.groups[0].threads)).toEqual(["pinned", "new", "old-ask"]);
  });

  it("shows no archived thread and no subagent", () => {
    const s = sidebarSections(
      [
        thread({ session: "gone", project: "p1", inbox: { state: "archived", archived_at: NOW - 5 } }),
        thread({ session: "child", project: "p1", status: "waiting", parent: { session: "x", kind: "child" } }),
        thread({ session: "started", project: "p1", parent: { session: "x", kind: "thread" } }),
      ],
      PROJECTS,
      NOW,
    );
    expect(s.groups.flatMap((g) => ids(g.threads))).toEqual(["started"]);
  });

  it("keeps a project with no thread as a group, and groups a thread of no project", () => {
    const s = sidebarSections([thread({ session: "a", project: "p1" }), thread({ session: "free" })], PROJECTS, NOW);
    expect(s.groups.map((g) => g.project?.name ?? null)).toEqual(["helyx", "ledger-api", null]);
    expect(ids(s.groups[2].threads)).toEqual(["free"]);
  });

  it("gives one group of no project when no project exists, and no group with zero threads", () => {
    const s = sidebarSections([thread({ session: "run", status: "running", active_at: NOW - 5 }), thread({ session: "idle" })], [], NOW);
    expect(s.groups.map((g) => g.project)).toEqual([null]);
    expect(ids(s.groups[0].threads)).toEqual(["run", "idle"]);
    expect(sidebarSections([], [], NOW).groups).toEqual([]);
  });
});

describe("the Activity filter and the status word of a row", () => {
  const inbox = (unread: boolean) => ({ pinned: false, snoozed_until: null, settled_at: null, archived_at: null, state: "active" as const, unread });

  it("keeps a thread that is unread, that runs, or that waits for you", () => {
    expect(hasActivity({ status: "running", inbox: inbox(false) })).toBe(true);
    expect(hasActivity({ status: "waiting", inbox: inbox(false) })).toBe(true);
    expect(hasActivity({ status: "idle", inbox: inbox(true) })).toBe(true);
    expect(hasActivity({ status: "idle", inbox: inbox(false) })).toBe(false);
  });

  it("says `Running`, `Waiting`, or `Done`, and no word for a thread with no news", () => {
    expect(statusWord({ status: "running", inbox: inbox(true) })).toBe("Running");
    expect(statusWord({ status: "waiting", inbox: inbox(false) })).toBe("Waiting");
    expect(statusWord({ status: "idle", inbox: inbox(true) })).toBe("Done");
    expect(statusWord({ status: "stopped", inbox: inbox(false) })).toBeNull();
  });
});

describe("times", () => {
  it("gives a short relative time", () => {
    expect(relativeTime(NOW - 5, NOW)).toBe("now");
    expect(relativeTime(NOW - 180, NOW)).toBe("3m");
    expect(relativeTime(NOW - 7200, NOW)).toBe("2h");
    expect(relativeTime(NOW - 3 * 86400, NOW)).toBe("3d");
  });

  it("gives a duration with tabular seconds", () => {
    expect(formatDuration(42_000)).toBe("42s");
    expect(formatDuration(125_000)).toBe("2m 05s");
    expect(formatDuration(120_000)).toBe("2m");
  });
});
