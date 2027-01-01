// Pure per-tab `{screen, params}` navigation state machine shared by Desktop
// `Shell` and Mobile `CanvasRoot`.

export type ScreenParamValue = string | number | boolean | null;
export type ScreenParams = Record<string, ScreenParamValue>;

export interface ScreenRoute {
  screen: string;
  params?: ScreenParams;
}

export interface ScreenNavState {
  activeTabId: string | null;
  stacks: Record<string, ScreenRoute[]>;
}

export const MAX_SCREEN_STACK_DEPTH = 16;

function hasOwn(obj: object, key: string): boolean {
  return Object.prototype.hasOwnProperty.call(obj, key);
}

function getOwn<T>(rec: Record<string, T>, key: string): T | undefined {
  return hasOwn(rec, key) ? rec[key] : undefined;
}

function setOwn<T>(rec: Record<string, T>, key: string, value: T): void {
  Object.defineProperty(rec, key, {
    value,
    enumerable: true,
    writable: true,
    configurable: true,
  });
}

function cloneWithOwn<T>(rec: Record<string, T>, key: string, value: T): Record<string, T> {
  const out: Record<string, T> = {};
  for (const [k, v] of Object.entries(rec)) setOwn(out, k, v);
  setOwn(out, key, value);
  return out;
}

function normalizeParams(params?: ScreenParams): ScreenParams | undefined {
  if (!params) return undefined;
  const out: ScreenParams = {};
  let count = 0;
  for (const [k, v] of Object.entries(params)) {
    if (v !== undefined) {
      setOwn(out, k, v);
      count++;
    }
  }
  return count > 0 ? out : undefined;
}

export function screenRoutesEqual(a: ScreenRoute | null, b: ScreenRoute | null): boolean {
  if (a === b) return true;
  if (!a || !b || a.screen !== b.screen) return false;
  const ap = normalizeParams(a.params);
  const bp = normalizeParams(b.params);
  if (!ap && !bp) return true;
  if (!ap || !bp) return false;
  const aKeys = Object.keys(ap);
  const bKeys = Object.keys(bp);
  if (aKeys.length !== bKeys.length) return false;
  return aKeys.every((k) => hasOwn(bp, k) && ap[k] === bp[k]);
}

function makeRoute(screen: string, params?: ScreenParams): ScreenRoute {
  const clean = normalizeParams(params);
  return clean ? { screen, params: clean } : { screen };
}

function capStack(stack: ScreenRoute[]): ScreenRoute[] {
  if (stack.length <= MAX_SCREEN_STACK_DEPTH) return stack;
  // Always keep the tab root at index 0 and drop the oldest intermediate entries.
  return [stack[0], ...stack.slice(-(MAX_SCREEN_STACK_DEPTH - 1))];
}

export function initialScreenNav(firstTabId: string | null): ScreenNavState {
  if (!firstTabId) return { activeTabId: null, stacks: {} };
  const stacks: Record<string, ScreenRoute[]> = {};
  setOwn(stacks, firstTabId, [{ screen: firstTabId }]);
  return { activeTabId: firstTabId, stacks };
}

export function activeScreenStack(state: ScreenNavState): readonly ScreenRoute[] {
  if (!state.activeTabId) return [];
  return getOwn(state.stacks, state.activeTabId) ?? [{ screen: state.activeTabId }];
}

export function currentScreenRoute(state: ScreenNavState): ScreenRoute | null {
  const stack = activeScreenStack(state);
  return stack.length > 0 ? stack[stack.length - 1] : null;
}

export function canGoBackScreen(state: ScreenNavState): boolean {
  return activeScreenStack(state).length > 1;
}

/**
 * Stable React key identifying the active tab, stack depth, screen, and params
 * so navigating between parameterized routes remounts local state and error guards.
 */
export function screenRouteKey(state: ScreenNavState): string {
  const stack = activeScreenStack(state);
  const route = stack.length > 0 ? stack[stack.length - 1] : null;
  if (!route) return "";
  const params = normalizeParams(route.params);
  const paramPart = params
    ? JSON.stringify(
        Object.keys(params)
          .sort()
          .map((k) => [k, params[k]]),
      )
    : "";
  return `${state.activeTabId ?? ""}\0${stack.length}\0${route.screen}\0${paramPart}`;
}

/**
 * Selects a top-level tab. Switching to another tab preserves its existing
 * back stack; re-selecting the already-active tab pops back to its root.
 */
export function selectScreenTab(
  state: ScreenNavState,
  tabId: string,
  tabIds: readonly string[],
): ScreenNavState {
  if (!tabIds.includes(tabId)) return state;
  const existing = getOwn(state.stacks, tabId);
  if (state.activeTabId === tabId) {
    if (!existing || existing.length <= 1) return state;
    return { ...state, stacks: cloneWithOwn(state.stacks, tabId, [existing[0]]) };
  }
  const nextStack = existing && existing.length > 0 ? existing : [{ screen: tabId }];
  return {
    activeTabId: tabId,
    stacks: cloneWithOwn(state.stacks, tabId, nextStack),
  };
}

/** Appends `{ screen, params }` onto the active tab's back stack. */
export function appendScreenRoute(
  state: ScreenNavState,
  screen: string,
  params?: ScreenParams,
  allowedIds?: readonly string[],
  fallbackTabId?: string | null,
): ScreenNavState {
  if (allowedIds && !allowedIds.includes(screen)) return state;
  const tabId = state.activeTabId ?? fallbackTabId ?? null;
  if (!tabId) return state;
  const current = getOwn(state.stacks, tabId) ?? [{ screen: tabId }];
  const route = makeRoute(screen, params);
  if (screenRoutesEqual(current[current.length - 1] ?? null, route)) return state;
  const next = capStack([...current, route]);
  return {
    activeTabId: tabId,
    stacks: cloneWithOwn(state.stacks, tabId, next),
  };
}

/** Pops the top route from the active tab's stack (no-op at root). */
export function popScreenRoute(state: ScreenNavState): ScreenNavState {
  if (!state.activeTabId) return state;
  const current = getOwn(state.stacks, state.activeTabId);
  if (!current || current.length <= 1) return state;
  return {
    ...state,
    stacks: cloneWithOwn(state.stacks, state.activeTabId, current.slice(0, -1)),
  };
}

/**
 * Navigates to `id` with optional `params`:
 * - Top-level tab without params -> selects that tab (preserving its stack; popping to root if re-selected).
 * - Top-level tab with params -> switches to that tab and opens the parameterized route.
 * - Non-tab / hidden detail screen -> opens on the active tab's back stack.
 */
export function openScreenRoute(
  state: ScreenNavState,
  id: string,
  tabIds: readonly string[],
  params?: ScreenParams,
  allowedIds?: readonly string[],
): ScreenNavState {
  const allowed = allowedIds ?? tabIds;
  if (!allowed.includes(id)) return state;
  const cleanParams = normalizeParams(params);
  if (tabIds.includes(id)) {
    if (!cleanParams) return selectScreenTab(state, id, tabIds);
    const switched = state.activeTabId === id ? state : selectScreenTab(state, id, tabIds);
    return appendScreenRoute(switched, id, cleanParams, allowed, id);
  }
  return appendScreenRoute(state, id, cleanParams, allowed, tabIds[0] ?? null);
}

/**
 * Reconciles tab stacks after screens hot-reload or a server switch.
 * Keeps valid per-tab stacks intact and drops stale screens/tabs cleanly.
 */
export function reconcileScreenNav(
  state: ScreenNavState,
  tabIds: readonly string[],
  allowedIds?: readonly string[],
): ScreenNavState {
  const allowed = new Set(allowedIds ?? tabIds);
  const tabSet = new Set(tabIds);
  const nextStacks: Record<string, ScreenRoute[]> = {};

  for (const [tabId, stack] of Object.entries(state.stacks)) {
    if (!tabSet.has(tabId)) continue;
    const filtered = Array.isArray(stack) ? stack.filter((r) => allowed.has(r.screen)) : [];
    setOwn(nextStacks, tabId, filtered.length > 0 ? filtered : [{ screen: tabId }]);
  }

  const nextActive =
    state.activeTabId && tabSet.has(state.activeTabId)
      ? state.activeTabId
      : (tabIds[0] ?? null);

  if (nextActive && !getOwn(nextStacks, nextActive)) {
    setOwn(nextStacks, nextActive, [{ screen: nextActive }]);
  }

  const sameActive = nextActive === state.activeTabId;
  const prevKeys = Object.keys(state.stacks);
  const nextKeys = Object.keys(nextStacks);
  const sameStacks =
    sameActive &&
    prevKeys.length === nextKeys.length &&
    nextKeys.every((k) => {
      const a = getOwn(state.stacks, k);
      const b = getOwn(nextStacks, k);
      return a && b && a.length === b.length && a.every((r, i) => screenRoutesEqual(r, b[i]));
    });

  return sameStacks ? state : { activeTabId: nextActive, stacks: nextStacks };
}
