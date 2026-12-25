// Live records feed fold (`docs/features/live-records.md`, `test/fixtures/wire/records.json`).

import { MAX_RECORD_ROWS } from "./bounds";
import type { RecordChange, RecordsFeedState, SessionRecord } from "./types";

export function createRecordsFeed(): RecordsFeedState {
  return { rows: [], more: false, ended: false };
}

function compareRecords(a: SessionRecord, b: SessionRecord): number {
  const rankA = a.status === "waiting" ? 0 : 1;
  const rankB = b.status === "waiting" ? 0 : 1;
  if (rankA !== rankB) return rankA - rankB;
  if (a.active_at !== b.active_at) return b.active_at - a.active_at;
  if (a.session < b.session) return -1;
  if (a.session > b.session) return 1;
  return 0;
}

function orderAndTrim(rows: SessionRecord[]): SessionRecord[] {
  const sorted = rows.slice().sort(compareRecords);
  while (sorted.length > MAX_RECORD_ROWS) {
    let victim = -1;
    for (let i = sorted.length - 1; i >= 0; i--) {
      if (sorted[i].status === "stopped") {
        victim = i;
        break;
      }
    }
    if (victim === -1) {
      for (let i = sorted.length - 1; i >= 0; i--) {
        if (sorted[i].status !== "waiting") {
          victim = i;
          break;
        }
      }
    }
    if (victim === -1) victim = sorted.length - 1;
    sorted.splice(victim, 1);
  }
  return sorted;
}

/** Replaces the records feed from a `records.subscribe` reply or a `records` full frame. */
export function applyRecordsSubscribed(records: SessionRecord[], more: boolean): RecordsFeedState {
  return { rows: orderAndTrim(records), more, ended: false };
}

/** Applies one `record` change (upsert or remove) while preserving order and the 1,024-row cap. */
export function applyRecordChange(feed: RecordsFeedState, change: RecordChange): RecordsFeedState {
  let rows: SessionRecord[];
  if (change.kind === "removed") {
    rows = feed.rows.filter((r) => r.session !== change.session);
  } else {
    const idx = feed.rows.findIndex((r) => r.session === change.record.session);
    if (idx >= 0) {
      rows = feed.rows.slice();
      rows[idx] = change.record;
    } else {
      rows = [...feed.rows, change.record];
    }
  }
  return { ...feed, rows: orderAndTrim(rows) };
}

/** Marks the records feed ended without clearing existing rows. */
export function applyRecordsEnd(feed: RecordsFeedState): RecordsFeedState {
  return { ...feed, ended: true };
}
