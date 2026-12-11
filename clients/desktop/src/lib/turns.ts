// The turns of a transcript, as a person sees them: each prompt opens a
// turn, and each finished turn ends with one footer line.

import type { Checkpoint, Message } from "./types";
import { transcriptRows, type TranscriptRow } from "./transcript";

export interface TurnView {
  /** 1 for the first turn. */
  index: number;
  /** The id of the row that opens the turn. */
  key: string;
  rows: TranscriptRow[];
  /** The turn runs now. */
  open: boolean;
  /** The count of tool calls of the turn. */
  tools: number;
}

/** Splits the rows at each user message. `running` marks the last turn as open. */
export function foldTurns(messages: Message[], waitingCalls: ReadonlySet<string>, running: boolean): TurnView[] {
  const turns: TurnView[] = [];
  for (const row of transcriptRows(messages, waitingCalls)) {
    if (row.kind === "user" || turns.length === 0) {
      turns.push({ index: turns.length + 1, key: row.id, rows: [], open: false, tools: 0 });
    }
    const turn = turns[turns.length - 1];
    turn.rows.push(row);
    if (row.kind === "tools") turn.tools += row.calls.length;
  }
  if (running && turns.length) turns[turns.length - 1].open = true;
  return turns;
}

export interface TurnCheckpoint {
  checkpoint: Checkpoint;
  /** The checkpoint of the turn before, when one exists. */
  previous: Checkpoint | null;
}

/**
 * Gives each finished turn its checkpoint. A message carries no turn id on
 * the wire, so the newest checkpoint goes to the newest finished turn, and so
 * on back in time. A turn that made no checkpoint gets none.
 */
export function assignCheckpoints(turns: TurnView[], checkpoints: Checkpoint[]): Map<string, TurnCheckpoint> {
  const finished = turns.filter((t) => !t.open);
  const sorted = [...checkpoints].sort((a, b) => a.created_at - b.created_at);
  const out = new Map<string, TurnCheckpoint>();
  for (let i = 1; i <= Math.min(finished.length, sorted.length); i++) {
    out.set(finished[finished.length - i].key, {
      checkpoint: sorted[sorted.length - i],
      previous: sorted[sorted.length - i - 1] ?? null,
    });
  }
  return out;
}
