import type { Undoable } from "../lib/undo";
import { keys } from "./ui";

export interface Toast {
  id: number;
  message: string;
  undo?: Undoable;
}

/** The newest toast. An action that can go back offers Undo for 5 seconds. */
export function Toasts({ toasts, onUndo }: { toasts: Toast[]; onUndo: (toast: Toast) => void }) {
  const toast = toasts[toasts.length - 1];
  if (!toast) return null;
  return (
    <div className="toast" role="status" key={toast.id}>
      <span>{toast.message}</span>
      {toast.undo ? (
        <button type="button" onClick={() => onUndo(toast)}>
          Undo <span className="k">{keys("⌘Z")}</span>
        </button>
      ) : (
        <span className="pad" />
      )}
    </div>
  );
}
