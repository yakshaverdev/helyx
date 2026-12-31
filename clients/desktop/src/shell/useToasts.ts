// The toasts of the frame. Each toast shows for the undo window, and the frame
// keeps the three newest.

import { useCallback, useEffect, useRef, useState } from "react";
import { UNDO_WINDOW_MS } from "../lib/undo";
import type { ToastAction } from "./regions";
import type { Toast } from "./Toasts";

export function useToasts() {
  const [toasts, setToasts] = useState<Toast[]>([]);
  const toastId = useRef(0);
  const timers = useRef(new Map<number, ReturnType<typeof setTimeout>>());
  const fired = useRef(new Set<number>());

  useEffect(() => {
    const active = timers.current;
    return () => {
      active.forEach(clearTimeout);
      active.clear();
    };
  }, []);

  const clearTimer = (id: number) => {
    const timer = timers.current.get(id);
    if (timer !== undefined) {
      clearTimeout(timer);
      timers.current.delete(id);
    }
  };

  const toast = useCallback((message: string, action?: ToastAction) => {
    const id = ++toastId.current;
    setToasts((all) => {
      const next = [...all.slice(-2), { id, message, action }];
      const kept = new Set(next.map((t) => t.id));
      for (const old of all) {
        if (!kept.has(old.id)) clearTimer(old.id);
      }
      return next;
    });
    const timer = setTimeout(() => {
      timers.current.delete(id);
      fired.current.delete(id);
      setToasts((all) => all.filter((t) => t.id !== id));
    }, UNDO_WINDOW_MS);
    timers.current.set(id, timer);
  }, []);

  const fail = useCallback((e: unknown) => toast(String(e instanceof Error ? e.message : e)), [toast]);

  /** Keeps the toasts that `keep` accepts. */
  const dropToasts = useCallback((keep: (toast: Toast) => boolean) => {
    setToasts((all) => {
      const next: Toast[] = [];
      for (const t of all) {
        if (keep(t)) next.push(t);
        else {
          clearTimer(t.id);
          fired.current.delete(t.id);
        }
      }
      return next;
    });
  }, []);

  /** Runs a toast's action once and dismisses the toast. */
  const runAction = useCallback(
    (t: Toast) => {
      if (!t.action || fired.current.has(t.id)) return;
      fired.current.add(t.id);
      clearTimer(t.id);
      setToasts((all) => all.filter((x) => x.id !== t.id));
      Promise.resolve()
        .then(() => t.action!.onClick())
        .catch(fail)
        .finally(() => fired.current.delete(t.id));
    },
    [fail],
  );

  return { toasts, toast, fail, dropToasts, runAction };
}
