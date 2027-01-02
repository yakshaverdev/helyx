// The turns of a transcript, as a person sees them: each prompt opens a
// turn, and each finished turn ends with one footer line.

import type { Message, ToolProgress } from "./types";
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
export function foldTurns(
  messages: Message[],
  waitingCalls: ReadonlySet<string>,
  running: boolean,
  toolProgress?: Record<string, ToolProgress>,
): TurnView[] {
  const turns: TurnView[] = [];
  for (const row of transcriptRows(messages, waitingCalls, toolProgress)) {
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
