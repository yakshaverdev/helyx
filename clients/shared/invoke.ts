// The error of a custom op (`Bridge.invoke`), with the code that the server
// or its product extension gave.

/** A custom op that failed. `code` is the error code of the server, such as
 * `unknown_op` or a code of the extension; null when the request did not
 * get an answer (not sent, a lost reply, a timeout). */
export class InvokeError extends Error {
  readonly code: string | null;

  constructor(code: string | null, message: string) {
    super(message);
    this.name = "InvokeError";
    this.code = code;
  }
}

// The reason of a failed send is `<code>: <text>` for an error answer of the
// server, and a plain line for a request that got no answer. A custom code is
// 1 to 64 printable non-space ASCII bytes without `:`, so no plain client
// sentence (which has spaces) matches it.
const ANSWER = /^([^\s:]{1,64}): ([\s\S]*)$/;

/** The error of the failed send whose outcome has `reason`. */
export function invokeError(reason: string): InvokeError {
  const answer = ANSWER.exec(reason);
  return answer ? new InvokeError(answer[1], answer[2]) : new InvokeError(null, reason);
}
