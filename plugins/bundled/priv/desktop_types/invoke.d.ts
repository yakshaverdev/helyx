// Public Desktop shell ABI for `@helyx/desktop-shell/lib/invoke`.

export declare class InvokeError extends Error {
  readonly code: string | null;
  constructor(code: string | null, message: string);
}

export declare function invokeError(reason: string): InvokeError;
