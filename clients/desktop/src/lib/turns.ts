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

/** Checkpoints use the settling prompt id. Turns without checkpoints (e.g. pre-steer prompts) keep the previous checkpoint. */
export function assignCheckpoints(turns: TurnView[], checkpoints: Checkpoint[]): Map<string, TurnCheckpoint> {
  const byTurn = new Map(checkpoints.map((c) => [c.turn_id, c]));
  const out = new Map<string, TurnCheckpoint>();
  let previous: Checkpoint | null = null;
  for (const turn of turns) {
    const checkpoint = turn.open ? null : byTurn.get(turn.key);
    if (checkpoint) {
      out.set(turn.key, { checkpoint, previous });
      previous = checkpoint;
    }
  }
  return out;
}
