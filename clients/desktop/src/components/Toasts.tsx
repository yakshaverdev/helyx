import { Undo2, X } from "lucide-react";
import type { Undoable } from "../lib/undo";
import { Kbd } from "./ui";

export interface Toast {
  id: number;
  message: string;
  undo?: Undoable;
}

export function Toasts({ toasts, onUndo, onDismiss }: { toasts: Toast[]; onUndo: (t: Toast) => void; onDismiss: (id: number) => void }) {
  return (
    <div className="toasts" role="status" aria-live="polite">
      {toasts.map((t) => (
        <div key={t.id} className="toast">
          <span>{t.message}</span>
          {t.undo && (
            <button type="button" className="toast-undo" onClick={() => onUndo(t)}>
              <Undo2 size={13} aria-hidden /> Undo <Kbd>⌘Z</Kbd>
            </button>
          )}
          <button type="button" className="icon-btn" aria-label="Dismiss" onClick={() => onDismiss(t.id)}>
            <X size={13} aria-hidden />
          </button>
        </div>
      ))}
    </div>
  );
}
