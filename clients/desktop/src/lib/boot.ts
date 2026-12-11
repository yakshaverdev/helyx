// Browser Preview Mode can open on a named state, so a person or a script
// can look at one surface: `#thread=s-regions&theme=dark&pane=changes`.

export interface BootParams {
  /** The session id of the thread to open. */
  thread?: string;
  theme?: "light" | "dark" | "system";
  accent?: string;
  /** The id of the Inspector detail to open. */
  pane?: string;
  /** `model`, `palette`, or `settings` (`settings:providers` names a page). */
  open?: string;
  /** `1` starts the bare shell, with no product. */
  safe?: string;
}

export function bootParams(hash: string): BootParams {
  return Object.fromEntries(new URLSearchParams(hash.replace(/^#/, ""))) as BootParams;
}
