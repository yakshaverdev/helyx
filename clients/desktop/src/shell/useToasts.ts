// The toasts of the frame. A toast shows for the undo window, and the frame
// keeps the three newest.

import { useCallback, useEffect, useRef, useState } from "react";
import { UNDO_WINDOW_MS, type Undoable } from "../lib/undo";
import type { Toast } from "./Toasts";

export function useToasts() {
  const [toasts, setToasts] = useState<Toast[]>([]);
  const toastId = useRef(0);
  const timers = useRef(new Set<ReturnType<typeof setTimeout>>());

  useEffect(() => {
    const active = timers.current;
    return () => {
      active.forEach(clearTimeout);
      active.clear();
    };
  }, []);

  const toast = useCallback((message: string, undoable?: Undoable) => {
    const id = ++toastId.current;
    setToasts((all) => [...all.slice(-2), { id, message, undo: undoable }]);
    const timer = setTimeout(() => {
      timers.current.delete(timer);
      setToasts((all) => all.filter((t) => t.id !== id));
    }, UNDO_WINDOW_MS);
    timers.current.add(timer);
  }, []);
  const fail = useCallback((e: unknown) => toast(String(e instanceof Error ? e.message : e)), [toast]);
  /** Keeps the toasts that `keep` accepts. */
  const dropToasts = useCallback((keep: (toast: Toast) => boolean) => setToasts((all) => all.filter(keep)), []);

  return { toasts, toast, fail, dropToasts };
}
