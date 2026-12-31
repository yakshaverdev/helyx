// Minimal react-dom declarations shipped for zero-Node Helyx products.

import type { Key, ReactNode, ReactPortal } from "react";

export declare function createPortal(
  children: ReactNode,
  container: Element | DocumentFragment,
  key?: Key | null,
): ReactPortal;

export declare function flushSync<R>(fn: () => R): R;
