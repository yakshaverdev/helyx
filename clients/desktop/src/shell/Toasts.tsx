import type { ToastAction } from "./regions";
import { keys } from "./ui";

export interface Toast {
  id: number;
  message: string;
  action?: ToastAction;
}

/** The newest toast, with an optional action button. */
export function Toasts({ toasts, onAction }: { toasts: Toast[]; onAction: (toast: Toast) => void }) {
  const toast = toasts[toasts.length - 1];
  if (!toast) return null;
  return (
    <div className="toast" role="status" key={toast.id}>
      <span>{toast.message}</span>
      {toast.action ? (
        <button type="button" onClick={() => onAction(toast)}>
          {toast.action.label}
          {toast.action.shortcut ? (
            <>
              {" "}
              <span className="k">{keys(toast.action.shortcut)}</span>
            </>
          ) : null}
        </button>
      ) : (
        <span className="pad" />
      )}
    </div>
  );
}
