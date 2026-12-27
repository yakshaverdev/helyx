// Calm inline error surface replacing silent empty fallbacks when a product
// screen, card, or contribution throws (#1175).

export interface FailedPartCardProps {
  /** Optional human name of the broken part, e.g. `"People"` or `"Changes"`. */
  name?: string;
  /** Resets the error boundary to retry rendering this part. */
  onRetry?: () => void;
  /** Rolls back to the last working version (only pass when real rollback is wired). */
  onUndo?: () => void;
  /** Enters offline Safe Mode so the user can inspect or repair the app. */
  onSafeMode?: () => void;
  /** Opens recovery or asks the builder to fix the broken part. */
  onFix?: () => void;
}

export function FailedPartCard({ name, onRetry, onUndo, onSafeMode, onFix }: FailedPartCardProps) {
  return (
    <div className="part-error" role="status" aria-live="polite">
      <div className="part-error-title">{name ? `${name} stopped working.` : "This part stopped working."}</div>
      <div className="part-error-text">Your data is safe.</div>
      <div className="part-error-acts">
        {onUndo && (
          <button type="button" className="btn ink" onClick={onUndo}>
            Undo last change
          </button>
        )}
        {!onUndo && onSafeMode && (
          <button type="button" className="btn ink" onClick={onSafeMode}>
            Open safe mode
          </button>
        )}
        {onFix && (
          <button type="button" className="btn quiet" onClick={onFix}>
            Fix it
          </button>
        )}
        {onRetry && (
          <button type="button" className="btn quiet" onClick={onRetry}>
            Try again
          </button>
        )}
      </div>
    </div>
  );
}
