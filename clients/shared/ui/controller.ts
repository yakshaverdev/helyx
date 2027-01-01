// Single-owner, zero-React state controllers for declarative `Helyx.UI` screens and forms.
// Shared identically by Desktop and Mobile so all lifecycle, pagination, reload,
// idempotency, sheet-ownership, and form-freeze guarantees live in one place and are
// directly testable in Node without a DOM or React Native runtime.

import type { ScreenParams } from "../screenNav";
import {
  buildFormSubmitParams,
  findFormByPath,
  findListByKey,
  findSheetByKey,
  initialFormValues,
  isDefiniteServerError,
  isSafeExternalUrl,
  makeRequestId,
  nodeContainsForm,
  parseUiActionOutcome,
  parseUiRenderReply,
  sheetActionKey,
  sheetContentPath,
  validateFormLocally,
  type PaginationMap,
} from "./helpers";
import type {
  UiAction,
  UiActionCall,
  UiFieldValue,
  UiFormNode,
  UiRenderReply,
  UiSheetAction,
} from "./types";

const RENDER_TIMEOUT_MS = 15_000;
const ACTION_TIMEOUT_MS = 15_000;
const INITIAL_RENDER_RETRY_MS = 1_000;
const MAX_RENDER_RETRY_MS = 10_000;

export function mergeScreenParams(
  base?: ScreenParams,
  extra?: Record<string, unknown>,
): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  if (base) {
    for (const [k, v] of Object.entries(base)) out[k] = v;
  }
  if (extra) {
    for (const [k, v] of Object.entries(extra)) {
      if (v !== undefined) out[k] = v;
    }
  }
  return out;
}

export function stableParamsKey(params?: ScreenParams | Record<string, unknown>): string {
  if (!params) return "";
  return JSON.stringify(
    Object.keys(params)
      .sort()
      .map((k) => [k, (params as Record<string, unknown>)[k]]),
  );
}

// --- Screen Controller ---

export interface ActiveSheetState {
  key: string;
  instance: number;
  sheet: UiSheetAction;
}

export interface ScreenControllerSnapshot {
  reply: UiRenderReply | null;
  error: string | null;
  loading: boolean;
  rendering: boolean;
  refreshing: boolean;
  queryMismatch: boolean;
  paginationByList: PaginationMap;
  loadingMoreKey: string | null;
  activeSheet: ActiveSheetState | null;
  sheetNotice: string | null;
  pendingConfirm: UiActionCall | null;
  actionBusy: boolean;
}

export interface FormSuccessEvent {
  formId: string;
  formPath: string;
  sheetInstance?: number;
  closeSheet: boolean;
  refresh: boolean;
  toast?: string;
  navigate?: { screen: string; params?: ScreenParams };
}

export interface ScreenControllerDeps {
  screenId: string;
  invoke: (op: string, params?: Record<string, unknown>, opts?: { timeoutMs?: number }) => Promise<unknown>;
  subscribeChanges: (topics: readonly string[], fn: () => void) => () => void;
  getInitialTopics: () => readonly string[];
  isConnected?: () => boolean;
  onOpenScreen: (screen: string, params?: ScreenParams) => void;
  onOpenChat: (opts: { prompt?: string; newThread?: boolean }) => void;
  onToast: (msg: string) => void;
  onCopy: (text: string, toast?: string) => void;
  onOpenUrl: (url: string) => void;
  /** Optional native confirmation prompt (e.g. Mobile Alert.alert). When omitted, sets `pendingConfirm`. */
  onConfirmAction?: (act: UiActionCall, confirm: () => void) => void;
  /** When true, action errors while a sheet is open also set `sheetNotice` (for native modals). */
  surfaceSheetNotice?: boolean;
  initialRetryMs?: number;
  maxRetryMs?: number;
}

export interface FormRefreshResult {
  ok: boolean;
  form: UiFormNode | null;
}

export interface DeclarativeScreenController {
  start: (initialRouteParams?: ScreenParams) => void;
  stop: () => void;
  subscribe: (listener: () => void) => () => void;
  getSnapshot: () => ScreenControllerSnapshot;
  setRouteParams: (params?: ScreenParams) => void;
  setSearchQuery: (paramName: string, query: string) => void;
  /** Runs a fresh `ui.render` starting AFTER this call and resolves true iff that render succeeded. */
  refresh: (opts?: { manual?: boolean }) => Promise<boolean>;
  loadMore: (targetListKey: string, cursor: string) => Promise<void>;
  triggerAction: (act: UiAction, ownerPath: string, actionIndex: number) => void;
  confirmPendingAction: () => void;
  cancelPendingConfirm: () => void;
  closeSheet: (expectedInstance?: number) => boolean;
  clearSheetNotice: (expectedInstance?: number) => void;
  showFeedback: (msg: string, expectedSheetInstance?: number) => void;
  handleFormSuccess: (opts: FormSuccessEvent) => Promise<FormRefreshResult>;
  reloadFormAt: (formPath: string, formId: string) => Promise<FormRefreshResult>;
}

export function createDeclarativeScreenController(
  deps: ScreenControllerDeps,
): DeclarativeScreenController {
  const initialRetryMs = deps.initialRetryMs ?? INITIAL_RENDER_RETRY_MS;
  const maxRetryMs = deps.maxRetryMs ?? MAX_RENDER_RETRY_MS;
  const isConnected = deps.isConnected ?? (() => true);

  let snapshot: ScreenControllerSnapshot = {
    reply: null,
    error: null,
    loading: true,
    rendering: false,
    refreshing: false,
    queryMismatch: false,
    paginationByList: {},
    loadingMoreKey: null,
    activeSheet: null,
    sheetNotice: null,
    pendingConfirm: null,
    actionBusy: false,
  };

  const listeners = new Set<() => void>();
  const update = (patch: Partial<ScreenControllerSnapshot>) => {
    snapshot = { ...snapshot, ...patch };
    for (const l of listeners) l();
  };

  let mounted = false;
  let routeParams: ScreenParams | undefined = undefined;
  let routeParamsKey = "";
  let queryOverride: Record<string, string> = {};
  let queryKey = "";

  let queryVersion = 0;
  let renderGen = 0;
  let renderedParams: Record<string, unknown> = {};
  let renderedQueryKey: string | null = null;

  let inFlight = false;
  let dirty = false;
  let activeWaiters: Array<(ok: boolean) => void> = [];
  let nextCycleWaiters: Array<(ok: boolean) => void> = [];

  let retryTimer: ReturnType<typeof setTimeout> | null = null;
  let retryDelay = initialRetryMs;

  let subscribedTopics: string[] = [];
  let subscribedKey = "";
  let unsubChanges: (() => void) | null = null;

  let sheetInstanceSeq = 0;
  let pendingAutoCloseSheetInstance: number | null = null;
  let actionBusy = false;
  let pendingActionReq: { key: string; id: string } | null = null;

  const clearRetry = () => {
    if (retryTimer !== null) {
      clearTimeout(retryTimer);
      retryTimer = null;
    }
  };

  const flushWaiters = (list: Array<(ok: boolean) => void>, ok: boolean) => {
    for (const resolve of list) resolve(ok);
  };

  const surfaceFeedback = (msg: string) => {
    if (
      deps.surfaceSheetNotice &&
      snapshot.activeSheet &&
      pendingAutoCloseSheetInstance !== snapshot.activeSheet.instance
    ) {
      update({ sheetNotice: msg });
    }
    deps.onToast(msg);
  };

  const syncSubscriptions = (topics: readonly string[]) => {
    const nextTopics = Array.from(new Set(["helyx.product", ...topics]));
    const nextKey = nextTopics.join("\u0000");
    if (nextKey === subscribedKey && unsubChanges !== null) return;

    const prevSet = new Set(subscribedTopics);
    const hadPrevious = unsubChanges !== null;
    const hasNewTopic = hadPrevious && nextTopics.some((t) => !prevSet.has(t));

    unsubChanges?.();
    subscribedTopics = nextTopics;
    subscribedKey = nextKey;
    unsubChanges = deps.subscribeChanges(nextTopics, () => {
      void drainRender();
    });

    // Catch up once when a reload introduces a brand-new topic so changes arriving during
    // the reload render window cannot be missed before the new subscription registers.
    if (hasNewTopic) void drainRender();
  };

  const drainRender = async (): Promise<void> => {
    if (!mounted) return;
    clearRetry();
    if (inFlight) {
      dirty = true;
      return;
    }
    inFlight = true;
    update({ rendering: true });
    try {
      do {
        dirty = false;
        activeWaiters = nextCycleWaiters;
        nextCycleWaiters = [];

        const myQueryVersion = queryVersion;
        const params = mergeScreenParams(routeParams, queryOverride);
        const appliedQueryKey = stableParamsKey(queryOverride);
        try {
          const raw = await deps.invoke(
            "ui.render",
            { screen: deps.screenId, params },
            { timeoutMs: RENDER_TIMEOUT_MS },
          );
          if (!mounted) return;
          if (myQueryVersion !== queryVersion) {
            // Re-queue waiters for the superseding query render.
            nextCycleWaiters = [...activeWaiters, ...nextCycleWaiters];
            activeWaiters = [];
            dirty = true;
            continue;
          }
          const parsed = parseUiRenderReply(raw);
          if (!parsed) {
            update({ error: "Unsupported screen payload.", loading: false, refreshing: false });
            flushWaiters(activeWaiters, false);
            activeWaiters = [];
            continue;
          }
          retryDelay = initialRetryMs;
          renderGen += 1;
          renderedParams = params;
          renderedQueryKey = appliedQueryKey;
          // Non-form sheets (e.g. searchable lists, detail panels) stay live across renders,
          // while form sheets remain immutable snapshots until submit or close.
          // If a non-form sheet's source disappears (or becomes a form sheet) on refresh,
          // close it rather than leaving stale items/actions on screen.
          let nextActiveSheet = snapshot.activeSheet;
          if (nextActiveSheet && !nodeContainsForm(nextActiveSheet.sheet.content)) {
            const refreshedSheet = findSheetByKey(parsed.tree, nextActiveSheet.key);
            if (refreshedSheet && !nodeContainsForm(refreshedSheet.content)) {
              nextActiveSheet = { ...nextActiveSheet, sheet: refreshedSheet };
              if (pendingAutoCloseSheetInstance === nextActiveSheet.instance) {
                pendingAutoCloseSheetInstance = null;
              }
            } else if (actionBusy) {
              // Defer auto-close while an action is still in flight so its reply retains
              // ownership of toast and navigation before the obsolete sheet closes.
              pendingAutoCloseSheetInstance = nextActiveSheet.instance;
            } else {
              nextActiveSheet = null;
              pendingAutoCloseSheetInstance = null;
            }
          }
          update({
            reply: parsed,
            activeSheet: nextActiveSheet,
            ...(nextActiveSheet === null ? { sheetNotice: null } : {}),
            paginationByList: {},
            queryMismatch: false,
            error: null,
            loading: false,
            refreshing: false,
          });
          syncSubscriptions(parsed.topics);
          flushWaiters(activeWaiters, true);
          activeWaiters = [];
        } catch (err) {
          if (!mounted) return;
          if (myQueryVersion !== queryVersion) {
            nextCycleWaiters = [...activeWaiters, ...nextCycleWaiters];
            activeWaiters = [];
            dirty = true;
            continue;
          }
          update({
            error: err instanceof Error ? err.message : String(err),
            loading: false,
            refreshing: false,
          });
          flushWaiters(activeWaiters, false);
          activeWaiters = [];
          if (!isDefiniteServerError(err) && !dirty && mounted) {
            const delay = retryDelay;
            retryDelay = Math.min(delay * 2, maxRetryMs);
            clearRetry();
            retryTimer = setTimeout(() => {
              retryTimer = null;
              void drainRender();
            }, delay);
          }
        }
      } while (dirty && mounted);
    } finally {
      inFlight = false;
      flushWaiters(activeWaiters, false);
      activeWaiters = [];
      flushWaiters(nextCycleWaiters, false);
      nextCycleWaiters = [];
      if (mounted) update({ rendering: false });
    }
  };

  const refresh = (opts?: { manual?: boolean }): Promise<boolean> => {
    if (!mounted) return Promise.resolve(false);
    if (opts?.manual) update({ refreshing: true });
    return new Promise<boolean>((resolve) => {
      nextCycleWaiters.push(resolve);
      if (inFlight) {
        dirty = true;
      } else {
        void drainRender();
      }
    });
  };

  const triggerQueryRender = () => {
    queryVersion += 1;
    renderGen += 1;
    retryDelay = initialRetryMs;
    clearRetry();
    update({
      paginationByList: {},
      queryMismatch: renderedQueryKey !== null && renderedQueryKey !== queryKey,
      loading: snapshot.reply === null ? true : snapshot.loading,
    });
    void drainRender();
  };

  const executeActionCall = async (act: UiActionCall): Promise<void> => {
    if (!isConnected() || actionBusy) return;
    const startSheetInstance = snapshot.activeSheet?.instance;
    const targetScreen = act.screen ?? deps.screenId;
    const actionKey = `${targetScreen}:${act.action}:${JSON.stringify(act.params ?? {})}`;
    const reqId =
      pendingActionReq && pendingActionReq.key === actionKey
        ? pendingActionReq.id
        : makeRequestId();
    pendingActionReq = { key: actionKey, id: reqId };

    actionBusy = true;
    update({ actionBusy: true, sheetNotice: null });
    try {
      const raw = await deps.invoke(
        "ui.action",
        {
          screen: targetScreen,
          action: act.action,
          params: act.params ?? {},
          request_id: reqId,
        },
        { timeoutMs: ACTION_TIMEOUT_MS },
      );
      if (!mounted) return;
      const outcome = parseUiActionOutcome(raw);
      if (!outcome) {
        surfaceFeedback("Unexpected action response.");
        return;
      }
      pendingActionReq = null;
      if (outcome.status === "ok") {
        const ownsClose =
          outcome.close_sheet === true &&
          startSheetInstance !== undefined &&
          snapshot.activeSheet?.instance === startSheetInstance;
        const ownsRoute =
          mounted &&
          (startSheetInstance !== undefined
            ? snapshot.activeSheet?.instance === startSheetInstance
            : snapshot.activeSheet === null);
        if (ownsClose) update({ activeSheet: null, sheetNotice: null });
        if (ownsRoute) {
          if (outcome.toast) deps.onToast(outcome.toast);
          if (outcome.navigate) deps.onOpenScreen(outcome.navigate.screen, outcome.navigate.params);
        }
        if (outcome.refresh !== false && mounted) void refresh();
      } else if (outcome.status === "conflict") {
        surfaceFeedback(outcome.message);
      } else if (outcome.status === "invalid") {
        const first = Object.values(outcome.errors)[0];
        surfaceFeedback(outcome.message ?? first ?? "Invalid action input.");
      }
    } catch (err) {
      if (isDefiniteServerError(err)) pendingActionReq = null;
      if (mounted) surfaceFeedback(err instanceof Error ? err.message : String(err));
    } finally {
      actionBusy = false;
      const shouldAutoClose =
        pendingAutoCloseSheetInstance !== null &&
        snapshot.activeSheet?.instance === pendingAutoCloseSheetInstance;
      pendingAutoCloseSheetInstance = null;
      if (mounted) {
        update({
          actionBusy: false,
          ...(shouldAutoClose ? { activeSheet: null, sheetNotice: null } : {}),
        });
      }
    }
  };

  return {
    start(initialRouteParams) {
      mounted = true;
      routeParams = initialRouteParams;
      routeParamsKey = stableParamsKey(initialRouteParams);
      syncSubscriptions(deps.getInitialTopics());
      triggerQueryRender();
    },

    stop() {
      mounted = false;
      pendingAutoCloseSheetInstance = null;
      clearRetry();
      unsubChanges?.();
      unsubChanges = null;
      flushWaiters(activeWaiters, false);
      activeWaiters = [];
      flushWaiters(nextCycleWaiters, false);
      nextCycleWaiters = [];
    },

    subscribe(listener) {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },

    getSnapshot() {
      return snapshot;
    },

    setRouteParams(params) {
      const nextKey = stableParamsKey(params);
      if (nextKey === routeParamsKey) return;
      routeParams = params;
      routeParamsKey = nextKey;
      if (mounted) triggerQueryRender();
    },

    setSearchQuery(paramName, query) {
      const nextOverride = { ...queryOverride, [paramName]: query };
      const nextKey = stableParamsKey(nextOverride);
      if (nextKey === queryKey) return;
      queryOverride = nextOverride;
      queryKey = nextKey;
      if (mounted) triggerQueryRender();
    },

    refresh,

    async loadMore(targetListKey, cursor) {
      if (!isConnected() || snapshot.loadingMoreKey !== null || inFlight || snapshot.queryMismatch) {
        return;
      }
      const myRenderGen = renderGen;
      const myQueryVersion = queryVersion;
      update({ loadingMoreKey: targetListKey });
      try {
        const params = { ...renderedParams, cursor };
        const raw = await deps.invoke(
          "ui.render",
          { screen: deps.screenId, params },
          { timeoutMs: RENDER_TIMEOUT_MS },
        );
        if (!mounted || myRenderGen !== renderGen || myQueryVersion !== queryVersion) return;
        const parsed = parseUiRenderReply(raw);
        if (!parsed) return;
        const nextList = findListByKey(parsed.tree, targetListKey, snapshot.paginationByList);
        if (nextList) {
          const existing = snapshot.paginationByList[targetListKey]?.items ?? [];
          const seen = new Set(existing.map((i) => i.id));
          update({
            paginationByList: {
              ...snapshot.paginationByList,
              [targetListKey]: {
                items: [...existing, ...nextList.items.filter((i) => !seen.has(i.id))],
                next: nextList.next ?? null,
              },
            },
          });
        }
      } catch (err) {
        if (mounted) deps.onToast(err instanceof Error ? err.message : String(err));
      } finally {
        if (mounted) update({ loadingMoreKey: null });
      }
    },

    triggerAction(act, ownerPath, actionIndex) {
      if (!isConnected() && act.type !== "copy" && act.type !== "open_url") return;
      switch (act.type) {
        case "action":
          if (act.confirm) {
            if (deps.onConfirmAction) {
              deps.onConfirmAction(act, () => void executeActionCall(act));
            } else {
              update({ pendingConfirm: act });
            }
          } else {
            void executeActionCall(act);
          }
          return;
        case "navigate":
          deps.onOpenScreen(act.screen, act.params);
          return;
        case "sheet": {
          const instance = ++sheetInstanceSeq;
          pendingAutoCloseSheetInstance = null;
          update({
            sheetNotice: null,
            activeSheet: {
              key: sheetActionKey(ownerPath, actionIndex, act.id),
              instance,
              sheet: act,
            },
          });
          return;
        }
        case "open_chat":
          deps.onOpenChat({ prompt: act.prompt, newThread: act.new_thread });
          return;
        case "copy":
          deps.onCopy(act.text, act.toast);
          return;
        case "open_url":
          if (!isSafeExternalUrl(act.url)) {
            surfaceFeedback("Blocked unsafe URL.");
            return;
          }
          deps.onOpenUrl(act.url);
          return;
      }
    },

    confirmPendingAction() {
      const act = snapshot.pendingConfirm;
      if (!act) return;
      update({ pendingConfirm: null });
      void executeActionCall(act);
    },

    cancelPendingConfirm() {
      if (snapshot.pendingConfirm) update({ pendingConfirm: null });
    },

    closeSheet(expectedInstance) {
      if (expectedInstance !== undefined && snapshot.activeSheet?.instance !== expectedInstance) {
        return false;
      }
      if (snapshot.activeSheet || snapshot.sheetNotice) {
        pendingAutoCloseSheetInstance = null;
        update({ activeSheet: null, sheetNotice: null });
        return true;
      }
      return false;
    },

    clearSheetNotice(expectedInstance) {
      if (expectedInstance !== undefined && snapshot.activeSheet?.instance !== expectedInstance) {
        return;
      }
      if (snapshot.sheetNotice !== null) {
        update({ sheetNotice: null });
      }
    },

    showFeedback(msg, expectedSheetInstance) {
      if (!mounted) return;
      if (snapshot.activeSheet?.instance !== expectedSheetInstance) return;
      if (expectedSheetInstance !== undefined && deps.surfaceSheetNotice) {
        update({ sheetNotice: msg });
      }
      deps.onToast(msg);
    },

    async handleFormSuccess(opts) {
      const ownsClose =
        opts.closeSheet &&
        opts.sheetInstance !== undefined &&
        snapshot.activeSheet?.instance === opts.sheetInstance;
      const ownsRoute =
        mounted &&
        (opts.sheetInstance !== undefined
          ? snapshot.activeSheet?.instance === opts.sheetInstance
          : snapshot.activeSheet === null);

      if (ownsClose) update({ activeSheet: null, sheetNotice: null });
      if (ownsRoute) {
        if (opts.toast) deps.onToast(opts.toast);
        if (opts.navigate) deps.onOpenScreen(opts.navigate.screen, opts.navigate.params);
      }

      if (!opts.refresh) return { ok: true, form: null };
      if (!mounted) return { ok: false, form: null };

      const ok = await refresh();
      if (!ok || !snapshot.reply) return { ok: false, form: null };

      // Stay-open sheet (`close_sheet: false`): resolve the submitted form by exact `formPath`
      // inside the refreshed sheet (handling both direct forms and forms inside sections).
      // If the sheet or form is no longer in the refreshed tree (e.g. a page-2 sheet cleared on
      // refresh), close the stale sheet so obsolete revisions or duplicate creates cannot be sent.
      if (
        !ownsClose &&
        opts.sheetInstance !== undefined &&
        snapshot.activeSheet?.instance === opts.sheetInstance
      ) {
        const updatedSheet = findSheetByKey(snapshot.reply.tree, snapshot.activeSheet.key);
        const updatedForm = updatedSheet
          ? findFormByPath(
              updatedSheet.content,
              opts.formPath,
              sheetContentPath(snapshot.activeSheet.key),
            )
          : null;
        if (updatedSheet && updatedForm && updatedForm.id === opts.formId) {
          update({ activeSheet: { ...snapshot.activeSheet, sheet: updatedSheet } });
          return { ok: true, form: updatedForm };
        }
        update({ activeSheet: null, sheetNotice: null });
        return { ok: true, form: null };
      }

      // Inline form: return the freshly rendered form at `formPath` (when same form id).
      if (opts.sheetInstance === undefined) {
        const updated = findFormByPath(snapshot.reply.tree, opts.formPath);
        return { ok: true, form: updated && updated.id === opts.formId ? updated : null };
      }
      return { ok: true, form: null };
    },

    async reloadFormAt(formPath, formId) {
      const ok = await refresh();
      if (!ok || !snapshot.reply) return { ok: false, form: null };
      const updated = findFormByPath(snapshot.reply.tree, formPath);
      return { ok: true, form: updated && updated.id === formId ? updated : null };
    },
  };
}

// --- Form Controller ---

export interface FormBanner {
  kind: "invalid" | "conflict" | "error";
  message: string;
}

export interface FormControllerSnapshot {
  /** The active frozen (while dirty/submitting) or latest (while clean) form definition. */
  form: UiFormNode;
  draft: Record<string, UiFieldValue>;
  dirty: boolean;
  errors: Record<string, string>;
  banner: FormBanner | null;
  submitting: boolean;
  /** True after a successful save whose post-save refresh failed; blocks duplicate submits until refreshed. */
  refreshBlocked: boolean;
}

export interface FormControllerDeps {
  initialForm: UiFormNode;
  formPath: string;
  defaultScreenId: string;
  inSheet: boolean;
  sheetInstance?: number;
  invoke: (op: string, params?: Record<string, unknown>, opts?: { timeoutMs?: number }) => Promise<unknown>;
  isConnected?: () => boolean;
  onSuccess: (opts: FormSuccessEvent) => Promise<FormRefreshResult>;
  onRefresh: () => Promise<FormRefreshResult>;
  onCloseSheet?: (expectedInstance?: number) => boolean | void;
  onClearSheetNotice?: (expectedInstance?: number) => void;
  onToast: (msg: string, expectedSheetInstance?: number) => void;
}

export interface DeclarativeFormController {
  subscribe: (listener: () => void) => () => void;
  getSnapshot: () => FormControllerSnapshot;
  syncForm: (incoming: UiFormNode) => void;
  setField: (name: string, value: UiFieldValue) => void;
  submit: () => Promise<void>;
  reloadLatest: () => Promise<void>;
}

export function createDeclarativeFormController(
  deps: FormControllerDeps,
): DeclarativeFormController {
  const isConnected = deps.isConnected ?? (() => true);

  let latestForm: UiFormNode = deps.initialForm;
  let pendingReq: { key: string; id: string } | null = null;
  let snapshot: FormControllerSnapshot = {
    form: deps.initialForm,
    draft: initialFormValues(deps.initialForm),
    dirty: false,
    errors: {},
    banner: null,
    submitting: false,
    refreshBlocked: false,
  };

  const listeners = new Set<() => void>();
  const update = (patch: Partial<FormControllerSnapshot>) => {
    snapshot = { ...snapshot, ...patch };
    for (const l of listeners) l();
  };

  return {
    subscribe(listener) {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },

    getSnapshot() {
      return snapshot;
    },

    syncForm(incoming) {
      const changedRef = incoming !== latestForm;
      latestForm = incoming;
      if (incoming.id !== snapshot.form.id) {
        pendingReq = null;
        update({
          form: incoming,
          draft: initialFormValues(incoming),
          dirty: false,
          refreshBlocked: false,
          errors: {},
          banner: null,
        });
        return;
      }
      // Recover from a failed post-save refresh once a genuinely new form render arrives.
      if (snapshot.refreshBlocked && changedRef && !snapshot.submitting) {
        update({
          form: incoming,
          draft: initialFormValues(incoming),
          dirty: false,
          refreshBlocked: false,
          errors: {},
          banner: null,
        });
        return;
      }
      // Clean and idle -> adopt the latest form definition and server defaults.
      // Dirty or submitting -> freeze the ENTIRE form (screen, action, params, fields, draft)
      // so background refreshes can never overwrite concurrency tokens or swap records mid-edit.
      if (!snapshot.dirty && !snapshot.submitting && !snapshot.refreshBlocked) {
        update({
          form: incoming,
          draft: initialFormValues(incoming),
        });
      }
    },

    setField(name, value) {
      if (snapshot.submitting || snapshot.refreshBlocked) return;
      pendingReq = null;
      const nextErrors = Object.prototype.hasOwnProperty.call(snapshot.errors, name)
        ? (() => {
            const copy = { ...snapshot.errors };
            delete copy[name];
            return copy;
          })()
        : snapshot.errors;
      update({
        dirty: true,
        draft: { ...snapshot.draft, [name]: value },
        errors: nextErrors,
      });
    },

    async submit() {
      if (!isConnected() || snapshot.submitting || snapshot.refreshBlocked) return;
      const active = snapshot.form;
      const localErrors = validateFormLocally(active, snapshot.draft);
      if (Object.keys(localErrors).length > 0) {
        update({ errors: localErrors, banner: null });
        return;
      }

      const targetScreen = active.screen ?? deps.defaultScreenId;
      const targetAction = active.action;
      // Pass explicit `active.params ?? {}` so an originally-empty params map stays empty.
      const submitParams = buildFormSubmitParams(active, snapshot.draft, active.params ?? {});
      const submitKey = `${targetScreen}:${targetAction}:${JSON.stringify(submitParams)}`;
      const reqId =
        pendingReq && pendingReq.key === submitKey ? pendingReq.id : makeRequestId();
      pendingReq = { key: submitKey, id: reqId };

      if (deps.inSheet) deps.onClearSheetNotice?.(deps.sheetInstance);
      update({ submitting: true, errors: {}, banner: null });
      try {
        const raw = await deps.invoke(
          "ui.action",
          {
            screen: targetScreen,
            action: targetAction,
            params: submitParams,
            request_id: reqId,
          },
          { timeoutMs: ACTION_TIMEOUT_MS },
        );
        const outcome = parseUiActionOutcome(raw);
        if (!outcome) {
          update({ banner: { kind: "error", message: "Unexpected response from server." } });
          return;
        }
        // Definite server outcome received -> rotate request_id for any future submission.
        pendingReq = null;
        if (outcome.status === "ok") {
          const closeSheet = deps.inSheet && outcome.close_sheet !== false;
          const shouldRefresh = outcome.refresh !== false;
          // Keep `submitting = true` across the post-save refresh so duplicate clicks are
          // impossible and the fresh server form lands before the form becomes interactive again.
          const result = await deps.onSuccess({
            formId: active.id,
            formPath: deps.formPath,
            sheetInstance: deps.sheetInstance,
            closeSheet,
            refresh: shouldRefresh,
            toast: outcome.toast,
            navigate: outcome.navigate,
          });
          if (!closeSheet && shouldRefresh) {
            if (!result.ok) {
              // Post-save refresh failed -> keep submit blocked until a fresh render arrives
              // so the user cannot accidentally duplicate-create or re-send an obsolete revision.
              update({
                dirty: false,
                refreshBlocked: true,
                banner: { kind: "error", message: "Saved, but could not refresh the screen." },
              });
            } else if (result.form) {
              latestForm = result.form;
              update({
                form: result.form,
                draft: initialFormValues(result.form),
                dirty: false,
                refreshBlocked: false,
                errors: {},
                banner: null,
              });
            } else {
              update({ dirty: false, refreshBlocked: true });
            }
          } else if (!closeSheet) {
            update({
              form: latestForm,
              draft: initialFormValues(latestForm),
              dirty: false,
              refreshBlocked: false,
              errors: {},
              banner: null,
            });
          } else {
            update({ dirty: false });
          }
          return;
        }
        if (outcome.status === "invalid") {
          update({
            errors: outcome.errors,
            banner: outcome.message ? { kind: "invalid", message: outcome.message } : null,
          });
          return;
        }
        if (outcome.status === "conflict") {
          update({
            errors: outcome.errors ?? {},
            banner: { kind: "conflict", message: outcome.message },
          });
        }
      } catch (err) {
        if (isDefiniteServerError(err)) pendingReq = null;
        update({ banner: { kind: "error", message: err instanceof Error ? err.message : String(err) } });
      } finally {
        update({ submitting: false });
      }
    },

    async reloadLatest() {
      if (snapshot.submitting) return;
      pendingReq = null;
      if (deps.inSheet) deps.onClearSheetNotice?.(deps.sheetInstance);
      update({ submitting: true });
      try {
        const res = await deps.onRefresh();
        if (!res.ok) {
          // Failed reload preserves the user's sheet/draft/conflict/blocked state instead of discarding it.
          deps.onToast(
            "Could not reload latest data.",
            deps.inSheet ? deps.sheetInstance : undefined,
          );
          return;
        }
        if (deps.inSheet) {
          const closed = deps.onCloseSheet?.(deps.sheetInstance);
          if (closed !== false) {
            deps.onToast("Reloaded — reopen the item to continue editing.");
          }
          return;
        }
        if (res.form) {
          latestForm = res.form;
          update({
            form: res.form,
            draft: initialFormValues(res.form),
            dirty: false,
            refreshBlocked: false,
            errors: {},
            banner: null,
          });
        } else {
          update({ dirty: false, refreshBlocked: true });
        }
      } finally {
        update({ submitting: false });
      }
    },
  };
}
