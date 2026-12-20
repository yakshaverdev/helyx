// The marks of a thread (pin, snooze, settle, archive, read) and their undo.
// A mark shows a toast with Undo; ⌘Z and the button of the toast run the
// same entry once.

import { useRef } from "react";
import type { Bridge } from "../lib/bridge";
import type { OrganizeAction, Thread } from "../lib/types";
import { UndoStack, type Undoable } from "../lib/undo";
import type { Toast } from "./Toasts";

const MARK_LABEL: Record<OrganizeAction["action"], string> = {
  pin: "Pinned",
  unpin: "Unpinned",
  snooze: "Snoozed",
  unsnooze: "The snooze ended",
  settle: "Settled",
  reopen: "Reopened",
  archive: "Archived",
  mark_read: "Marked as read",
};

function inverse(thread: Thread, action: OrganizeAction): OrganizeAction | null {
  switch (action.action) {
    case "pin":
      return { action: "unpin" };
    case "unpin":
      return { action: "pin" };
    case "snooze":
      return { action: "unsnooze" };
    case "settle":
    case "archive":
      return { action: "reopen" };
    case "reopen":
      return thread.inbox.archived_at !== null ? { action: "archive" } : { action: "settle" };
    default:
      return null;
  }
}

interface Input {
  bridge: Bridge;
  selected: string | null;
  /** Leaves the open thread: a thread that is settled, archived, or snoozed goes out of view. */
  deselect: () => void;
  toast: (message: string, undo?: Undoable) => void;
  dropToasts: (keep: (toast: Toast) => boolean) => void;
  fail: (e: unknown) => void;
}

export function useMarks({ bridge, selected, deselect, toast, dropToasts, fail }: Input) {
  const undo = useRef(new UndoStack());

  const mark = (t: Thread, action: OrganizeAction) => {
    const back = inverse(t, action);
    bridge.organizeSession(t.session, action).then(() => {
      const entry: Undoable | undefined = back ? { label: MARK_LABEL[action.action], undo: () => bridge.organizeSession(t.session, back) } : undefined;
      if (entry) undo.current.push(entry);
      toast(`${MARK_LABEL[action.action]}: ${t.title}`, entry);
      if ((action.action === "settle" || action.action === "archive" || action.action === "snooze") && selected === t.session) deselect();
    }, fail);
  };

  const runUndo = (entry: Undoable | undefined) => {
    if (!entry) return toast("Nothing to undo");
    dropToasts((t) => t.undo !== entry);
    Promise.resolve(entry.undo()).then(() => toast(`Undone: ${entry.label}`), fail);
  };

  /** ⌘Z: the undo of the newest mark. */
  const undoLast = () => runUndo(undo.current.pop());

  /** The Undo button of a toast. */
  const onToastUndo = (t: Toast) => {
    if (t.undo && undo.current.remove(t.undo)) runUndo(t.undo);
    dropToasts((x) => x.id !== t.id);
  };

  return { mark, undoLast, onToastUndo };
}
