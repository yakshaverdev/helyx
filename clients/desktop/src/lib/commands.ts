// The slash commands of the composer that do not go to the model as a prompt.

export type ComposerCommand =
  | { kind: "message"; text: string }
  | { kind: "btw"; question: string }
  | { kind: "handoff"; goal: string };

/** Reads `/btw <question>` and `/handoff [goal]`; any other text is a message. */
export function parseComposerCommand(input: string): ComposerCommand {
  const text = input.trim();
  const match = /^\/(btw|handoff)(?:\s+([\s\S]*))?$/i.exec(text);
  if (!match) return { kind: "message", text };
  const rest = (match[2] ?? "").trim();
  if (match[1].toLowerCase() === "btw") {
    return rest ? { kind: "btw", question: rest } : { kind: "message", text };
  }
  return { kind: "handoff", goal: rest };
}

/** Pastes at or over this many bytes go to a file, not into the composer. */
export const LARGE_PASTE_BYTES = 32 * 1024;

export function isLargePaste(text: string): boolean {
  return new TextEncoder().encode(text).length >= LARGE_PASTE_BYTES;
}
