// The code font and the code size of this client. Settings → Appearance sets
// them, and the shell puts them on the root as `--mono` and `--code-size`.

/** The code fonts: the value of the setting, its label, and the font stack. */
export const CODE_FONTS: { value: string; label: string; stack: string }[] = [
  { value: "commit", label: "Commit Mono", stack: '"Commit Mono", ui-monospace, "SF Mono", Menlo, monospace' },
  { value: "system", label: "System mono", stack: 'ui-monospace, "SF Mono", Menlo, Consolas, monospace' },
  { value: "courier", label: "Courier", stack: '"Courier New", Courier, monospace' },
];

/** The code size in px: the default and the range of the setting. */
export const CODE_SIZE = { default: 12, min: 10, max: 16 };

/** The font stack of a `Code font` value. A value that is not known gives the first font. */
export function codeFontStack(value: string): string {
  return (CODE_FONTS.find((f) => f.value === value) ?? CODE_FONTS[0]).stack;
}

/** The code size in px, kept in the range of the setting. */
export function codeSize(value: number): number {
  return Number.isFinite(value) ? Math.min(CODE_SIZE.max, Math.max(CODE_SIZE.min, Math.round(value))) : CODE_SIZE.default;
}
