// The checkpoints of a thread: the Git state that the server keeps at the end
// of each turn. A checkpoint carries the id of the prompt that opened its turn.

import type { TurnView } from "../../../../clients/desktop/src/lib/turns";
import type { Checkpoint } from "./ops";

export interface TurnCheckpoint {
  checkpoint: Checkpoint;
  /** The checkpoint of the turn before, when one exists. */
  previous: Checkpoint | null;
}

export const byTurnId = (checkpoints: Checkpoint[]): Map<string, Checkpoint> => new Map(checkpoints.map((c) => [c.turn_id, c]));

/** The checkpoint of a finished turn: the one that its opening prompt names. An open turn has none. */
export function checkpointOf(turn: TurnView, byTurn: ReadonlyMap<string, Checkpoint>): Checkpoint | null {
  return turn.open ? null : byTurn.get(turn.key) ?? null;
}

/** Checkpoints use the settling prompt id. Turns without checkpoints (e.g. pre-steer prompts) keep the previous checkpoint. */
export function assignCheckpoints(turns: TurnView[], checkpoints: Checkpoint[]): Map<string, TurnCheckpoint> {
  const byTurn = byTurnId(checkpoints);
  const out = new Map<string, TurnCheckpoint>();
  let previous: Checkpoint | null = null;
  for (const turn of turns) {
    const checkpoint = checkpointOf(turn, byTurn);
    if (checkpoint) {
      out.set(turn.key, { checkpoint, previous });
      previous = checkpoint;
    }
  }
  return out;
}
