import { describe, expect, it } from "vitest";
import { attentionGroups, filterThreads, relativeTime, sections, threadsOf, tomorrowAtNine, type Thread } from "../lib/attention";
import { projectGrouping } from "../../../../apps/coding_agent/clients/mobile/grouping";
import { EMPTY_SNAPSHOT, type Inbox } from "../lib/types";

const NOW = 1_800_000_000;
const OPEN: Inbox = { pinned: false, snoozedUntil: null, settledAt: null, archivedAt: null, lastReadSeq: 0, state: "active", unread: false };

function thread(id: string, extra: Partial<Thread> = {}): Thread {
  return { id, title: id, project: "helyx", cwd: "/home/dev/helyx", model: "kestrel/large-4", status: "idle", activeAt: NOW - 60, inbox: OPEN, child: false, ...extra };
}

describe("sections", () => {
  it("puts waiting threads in Needs you newest-first across projects, even when snoozed", () => {
    const waiting = sections(
      [thread("a", { status: "waiting", activeAt: NOW - 10, project: "site" }), thread("b", { status: "waiting", activeAt: NOW - 5 }), thread("c")],
      NOW,
      projectGrouping,
    );
    expect(waiting.needs.map((t) => t.id)).toEqual(["b", "a"]);
    expect(waiting.groups.flatMap((g) => g.threads.map((t) => t.id))).toEqual(["c"]);

    const snoozed = sections([thread("a", { status: "waiting", inbox: { ...OPEN, snoozedUntil: NOW + 100 } })], NOW);
    expect(snoozed.needs).toHaveLength(1);
    expect(snoozed.snoozed).toHaveLength(0);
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

  it("falls back to Working and Idle in the bare shell and omits empty groups", () => {
    const s = sections([thread("run", { status: "running" }), thread("idle"), thread("other", { project: "site" })], NOW);
    expect(s.groups.map((g) => g.label)).toEqual(["Working", "Idle"]);
    expect(s.groups[1].threads.map((t) => t.id)).toEqual(["idle", "other"]);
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

describe("threadsOf and helpers", () => {
  it("maps live sessions without Hub, handles null cwd, and filters titles by each word", () => {
    const threads = threadsOf({
      ...EMPTY_SNAPSHOT,
      live: [
        { id: "x", instanceId: "i", cwd: "/a/b/proj", model: "m", running: true },
        { id: "no-cwd", instanceId: "i2", cwd: null, model: "m", running: false },
      ],
    });
    expect(threads[0]).toMatchObject({ id: "x", title: "proj", status: "running" });
    expect(threads[1]).toMatchObject({ id: "no-cwd", title: "no-cwd", cwd: null, status: "idle" });
    const grouped = projectGrouping([
      thread("n1", { project: null, cwd: null }),
      thread("p1", { project: "helyx", cwd: null }),
      thread("p2", { project: "helyx", cwd: "/home/dev/helyx" }),
    ]);
    expect(grouped).toMatchObject([
      { key: "No project", cwd: null },
      { key: "helyx", cwd: "/home/dev/helyx" },
    ]);
    expect(filterThreads([thread("a", { title: "Fix the pairing race" }), thread("b", { title: "Docs" })], "pair race").map((t) => t.id)).toEqual(["a"]);
  });

  it("formats relative times in tabular steps and snoozes until tomorrow at 9:00", () => {
    for (const [delta, want] of [[30, "now"], [120, "2m"], [7_200, "2h"], [172_800, "2d"]] as const) {
      expect(relativeTime(NOW - delta, NOW), `${delta}s ago`).toBe(want);
    }
    const until = new Date(tomorrowAtNine(new Date(2026, 11, 11, 22, 15)) * 1000);
    expect(until.getDate()).toBe(12);
    expect(until.getHours()).toBe(9);
    expect(until.getMinutes()).toBe(0);
  });
});
