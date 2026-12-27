// Revisions & Recovery settings panel: offline-capable Safe Mode toggle,
// rollback trigger, and recent app revisions (#1175).

import type { RevisionEntry } from "../../../shared/pluginConfig";

interface RecoveryPanelProps {
  safeMode: boolean;
  onEnterSafeMode: () => void;
  onLeaveSafeMode: () => void;
  onRestore?: () => void;
  revisions?: RevisionEntry[];
}

export function RecoveryPanel({
  safeMode,
  onEnterSafeMode,
  onLeaveSafeMode,
  onRestore,
  revisions = [],
}: RecoveryPanelProps) {
  return (
    <div className="plg-panel">
      <div className="srow">
        <div>
          <div className="st">App mode</div>
          <div className="ss">
            {safeMode
              ? "Safe mode is on. Product screens are paused and your data is safe."
              : "Running full app. Hold ⇧ at launch or use Helyx → Restore / Safe Mode… anytime."}
          </div>
        </div>
        <button
          type="button"
          className="btn quiet"
          onClick={safeMode ? onLeaveSafeMode : onEnterSafeMode}
        >
          {safeMode ? "Resume full app" : "Enter safe mode"}
        </button>
      </div>

      {onRestore && (
        <div className="srow">
          <div>
            <div className="st">Restore previous version</div>
            <div className="ss">Go back to the last working version without needing a model or network.</div>
          </div>
          <button type="button" className="btn ink" onClick={onRestore}>
            Go back to before last change
          </button>
        </div>
      )}

      {revisions.length > 0 && (
        <>
          <h3 className="s-sub">Recent changes</h3>
          {revisions.map((rev) => (
            <div key={rev.id} className="srow">
              <div>
                <div className="st">{rev.summary}</div>
                <div className="ss">
                  {new Date(rev.at * 1000).toLocaleString()}
                  {rev.source ? ` · ${rev.source}` : ""}
                </div>
              </div>
              <span className="sval mono">{rev.id.slice(0, 7)}</span>
            </div>
          ))}
        </>
      )}
    </div>
  );
}
