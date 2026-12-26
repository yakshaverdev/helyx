// The checkpoints of a thread: the state of the files that the server keeps
// at the end of each turn. Helyx Code asks for them when a thread opens and
// when a turn ends, and gives each finished turn its `Restore` fact.

import type { TurnSummary } from "../../../../clients/mobile/src/lib/transcript";
import type { ShellContext, TurnFact } from "../../../../clients/mobile/src/shell/contributions";
import { codingOf, codingState, type Checkpoint } from "./codingStore";

/** The short id of a checkpoint: the first 7 characters of its sha. */
export function shortSha(sha: string): string {
  return sha.slice(0, 7);
}

const byTurnCache = new WeakMap<Checkpoint[], Map<string, Checkpoint>>();

function byTurnId(checkpoints: Checkpoint[]): Map<string, Checkpoint> {
  let map = byTurnCache.get(checkpoints);
  if (!map) {
    map = new Map();
    for (const c of checkpoints) map.set(c.turnId, c);
    byTurnCache.set(checkpoints, map);
  }
  return map;
}

/** Only the matching opening prompt can identify a checkpoint. An open turn has none. */
export function checkpointOf(turn: TurnSummary, checkpoints: Checkpoint[]): Checkpoint | null {
  return turn.open ? null : byTurnId(checkpoints).get(turn.key) ?? null;
}

/** The checkpoint of a turn of the open thread, from the list that the product keeps. */
export function turnCheckpoint(turn: TurnSummary, { state, thread }: ShellContext): Checkpoint | null {
  return thread ? checkpointOf(turn, codingState(state).checkpoints[thread.id] ?? []) : null;
}

/** Asks for the checkpoints of the thread. */
export function requestCheckpoints({ store, thread }: ShellContext): void {
  if (thread) void codingOf(store).requestCheckpoints(thread.id);
}

/** `Restore 4be01c2`: the menu that puts the files back to the end of the turn. */
export function restoreFact(turn: TurnSummary, ctx: ShellContext): TurnFact | null {
  const { store, thread } = ctx;
  const checkpoint = turnCheckpoint(turn, ctx);
  if (!checkpoint || !thread) return null;
  const title = `Restore ${shortSha(checkpoint.sha)}`;
  return {
    key: "restore",
    text: title,
    menu: {
      title,
      items: [
        {
          title: "Files",
          detail: "The work tree goes back to the end of this turn. The conversation stays.",
          onPress: () => void codingOf(store).restore(thread.id, checkpoint.turnId),
        },
      ],
    },
  };
}
