// The checkpoint timeline of a thread: each finished turn that has a
// checkpoint ends with a `Restore` control. One request gives the checkpoints
// of all turns. The request runs again after each turn that ends.

import { useEffect, useMemo, useState } from "react";
import type { TurnView } from "../../../../clients/desktop/src/lib/turns";
import { Icon } from "../../../../clients/desktop/src/shell/icons";
import type { ShellApi, TurnFoot } from "../../../../clients/desktop/src/shell/regions";
import { Menu, useDismiss } from "../../../../clients/desktop/src/shell/ui";
import { byTurnId, checkpointOf } from "./checkpoints";
import { checkpointsList, checkpointsRestore, type Checkpoint } from "./ops";

/** A hook, once for the current thread: the `Restore` control of each turn. */
export function useCheckpoints(api: ShellApi): TurnFoot {
  const { bridge, toast } = api;
  const session = api.view?.session ?? null;
  const hasWorkspace = Boolean(api.thread?.cwd);
  const [checkpoints, setCheckpoints] = useState<Checkpoint[]>([]);
  /** The checkpoint that the person restored last. */
  const [restored, setRestored] = useState<string | null>(null);
  const finished = api.turns.filter((t) => !t.open).length;

  useEffect(() => {
    if (!session || !hasWorkspace) return setCheckpoints([]);
    let live = true;
    checkpointsList(bridge, session).then((list) => live && setCheckpoints(list), () => live && setCheckpoints([]));
    return () => {
      live = false;
    };
  }, [bridge, session, hasWorkspace, finished]);

  // The control does not change while a turn streams: the transcript changes, and the checkpoints do not.
  return useMemo(() => {
    const byTurn = byTurnId(checkpoints);
    return (turn) => {
      const checkpoint = checkpointOf(turn, byTurn);
      if (!checkpoint || !session) return null;
      const restore = () =>
        checkpointsRestore(bridge, session, checkpoint.turn_id).then(
          () => {
            setRestored(checkpoint.turn_id);
            toast(`Restored the files to the end of turn ${turn.index}`);
          },
          (e) => toast(String(e instanceof Error ? e.message : e)),
        );
      return <Restore turn={turn} checkpoint={checkpoint} restored={restored === checkpoint.turn_id} onRestore={restore} />;
    };
  }, [bridge, toast, session, checkpoints, restored]);
}

function Restore({ turn, checkpoint, restored, onRestore }: { turn: TurnView; checkpoint: Checkpoint; restored: boolean; onRestore: () => void }) {
  const [menu, setMenu] = useState(false);
  const anchor = useDismiss<HTMLSpanElement>(menu, () => setMenu(false));
  return (
    <span className="foot-part">
      <span className="sep" />
      <span className="anchor" ref={anchor}>
        <button type="button" className="tbtn" aria-expanded={menu} disabled={restored} onClick={() => setMenu((m) => !m)}>
          <Icon name="restore" small />
          {restored ? "Restored" : "Restore"} <span className="mono">{checkpoint.sha.slice(0, 7)}</span>
        </button>
        {menu && (
          <Menu
            label={`Restore to the end of turn ${turn.index}`}
            place="down right"
            width={280}
            items={[{ value: "files", label: "Files", detail: "The files go back to this checkpoint. The conversation stays as it is." }]}
            onPick={() => {
              setMenu(false);
              onRestore();
            }}
          />
        )}
      </span>
    </span>
  );
}
