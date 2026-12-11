import { describe, expect, it } from "vitest";
import { attentionGroups, filterThreads, relativeTime, sections, threadsOf, tomorrowAtNine, type Thread } from "../lib/attention";
import { projectGrouping } from "../products/coding_agent/grouping";
import { EMPTY_SNAPSHOT, type Inbox } from "../lib/types";

const NOW = 1_800_000_000;
const OPEN: Inbox = { pinned: false, snoozedUntil: null, settledAt: null, archivedAt: null, lastReadSeq: 0, state: "active", unread: false };

function thread(id: string, extra: Partial<Thread> = {}): Thread {
  return { id, title: id, project: "helyx", cwd: "/home/dev/helyx", model: "kestrel/large-4", status: "idle", activeAt: NOW - 60, inbox: OPEN, child: false, ...extra };
}

describe("sections", () => {
  it("puts each waiting thread in Needs you across all projects, newest first", () => {
    const s = sections(
      [thread("a", { status: "waiting", activeAt: NOW - 10, project: "site" }), thread("b", { status: "waiting", activeAt: NOW - 5 }), thread("c")],
      NOW,
      projectGrouping,
    );
    expect(s.needs.map((t) => t.id)).toEqual(["b", "a"]);
    expect(s.groups.flatMap((g) => g.threads.map((t) => t.id))).toEqual(["c"]);
  });

  it("keeps a thread that needs you in Needs you even when snoozed or settled", () => {
    const s = sections([thread("a", { status: "waiting", inbox: { ...OPEN, snoozedUntil: NOW + 100 } })], NOW);
    expect(s.needs).toHaveLength(1);
    expect(s.snoozed).toHaveLength(0);
  });

  it("groups open threads by project, pinned first, with the cwd for a new thread", () => {
    const s = sections(
      [
        thread("old", { activeAt: NOW - 500 }),
        thread("pinned", { activeAt: NOW - 900, inbox: { ...OPEN, pinned: true } }),
        thread("site-1", { project: "site", cwd: "/home/dev/site" }),
      ],
      NOW,
      projectGrouping,
    );
    expect(s.groups.map((g) => g.label)).toEqual(["helyx", "site"]);
    expect(s.groups[0].threads.map((t) => t.id)).toEqual(["pinned", "old"]);
    expect(s.groups[1].cwd).toBe("/home/dev/site");
  });

  it("falls back to Working and Idle in the bare shell", () => {
    const s = sections([thread("run", { status: "running" }), thread("idle"), thread("other", { project: "site" })], NOW);
    expect(s.groups.map((g) => g.label)).toEqual(["Working", "Idle"]);
    expect(s.groups[1].threads.map((t) => t.id)).toEqual(["idle", "other"]);
  });

  it("draws no empty attention group", () => {
    expect(attentionGroups([thread("idle")]).map((g) => g.key)).toEqual(["idle"]);
  });

  it("collects Snoozed (soonest first) and Settled, and hides archived threads and subagents", () => {
    const s = sections(
      [
        thread("z1", { inbox: { ...OPEN, snoozedUntil: NOW + 900 } }),
        thread("z2", { inbox: { ...OPEN, snoozedUntil: NOW + 100 } }),
        thread("expired", { inbox: { ...OPEN, snoozedUntil: NOW - 1 } }),
        thread("done", { inbox: { ...OPEN, state: "settled", settledAt: NOW - 5 } }),
        thread("gone", { inbox: { ...OPEN, state: "archived", archivedAt: NOW - 5 } }),
        thread("child", { child: true }),
      ],
      NOW,
    );
    expect(s.snoozed.map((t) => t.id)).toEqual(["z2", "z1"]);
    expect(s.settled.map((t) => t.id)).toEqual(["done"]);
    expect(s.groups.flatMap((g) => g.threads.map((t) => t.id))).toEqual(["expired"]);
  });
});

describe("threadsOf", () => {
  it("reads live sessions on a server with no Hub", () => {
    const threads = threadsOf({ ...EMPTY_SNAPSHOT, live: [{ id: "x", instanceId: "i", cwd: "/a/b/proj", model: "m", running: true }] });
    expect(threads[0]).toMatchObject({ id: "x", title: "proj", status: "running" });
  });
});

describe("helpers", () => {
  it("filters titles by each word", () => {
    expect(filterThreads([thread("a", { title: "Fix the pairing race" }), thread("b", { title: "Docs" })], "pair race").map((t) => t.id)).toEqual(["a"]);
  });

  it("formats relative times in tabular steps", () => {
    expect(relativeTime(NOW - 30, NOW)).toBe("now");
    expect(relativeTime(NOW - 120, NOW)).toBe("2m");
    expect(relativeTime(NOW - 7_200, NOW)).toBe("2h");
    expect(relativeTime(NOW - 172_800, NOW)).toBe("2d");
  });

  it("snoozes a swipe until tomorrow at 9:00", () => {
    const at = new Date(2026, 11, 11, 22, 15);
    const until = new Date(tomorrowAtNine(at) * 1000);
    expect([until.getDate(), until.getHours(), until.getMinutes()]).toEqual([12, 9, 0]);
  });
});
