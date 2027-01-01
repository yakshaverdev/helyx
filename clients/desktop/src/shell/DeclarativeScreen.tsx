// Native Desktop renderer for declarative `Helyx.UI` v1 screens.
// Renders pure JSON trees from `ui.render` with `DESIGN.md` tokens, live-updated
// sheets with dirty-draft preservation, per-list pagination, idempotent retries,
// 2-pane master-detail split for `list.detail_screen`, and native `openExternalUrl`.

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { ScreenParams } from "../../../shared/screenNav";
import {
  buildFormSubmitParams,
  filterListItems,
  findListByKey,
  findSheetByKey,
  initialFormValues,
  isDefiniteServerError,
  isSafeExternalUrl,
  listKeyOf,
  makeRequestId,
  mergeFormDraft,
  nodePathSegment,
  parseUiActionOutcome,
  parseUiRenderReply,
  sheetActionKey,
  sheetContentPath,
  validateFormLocally,
  type ListPaginationState,
  type UiAction,
  type UiActionCall,
  type UiConfirm,
  type UiField,
  type UiFieldValue,
  type UiFormNode,
  type UiListItem,
  type UiListNode,
  type UiNode,
  type UiRenderReply,
  type UiSheetAction,
} from "../../../shared/ui";
import { resolveUiFallbackText } from "../../../shared/uiFallback";
import { desktopUiIcon } from "./declarativeIcons";
import { Icon } from "./icons";
import { Markdown } from "./Markdown";
import type { ShellApi } from "./regions";
import { copyText, useDismiss } from "./ui";

const RENDER_TIMEOUT_MS = 15_000;
const ACTION_TIMEOUT_MS = 15_000;
const INITIAL_RENDER_RETRY_MS = 1_000;
const MAX_RENDER_RETRY_MS = 10_000;

function mergeParams(base?: ScreenParams, extra?: Record<string, unknown>): Record<string, unknown> {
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

function stableParamsKey(params?: ScreenParams | Record<string, unknown>): string {
  if (!params) return "";
  return JSON.stringify(
    Object.keys(params)
      .sort()
      .map((k) => [k, (params as Record<string, unknown>)[k]]),
  );
}

interface ActionHandlers {
  screenId: string;
  api: ShellApi;
  busy: boolean;
  rendering: boolean;
  queryMismatch: boolean;
  onAction: (act: UiAction, ownerPath: string, actionIndex: number) => void;
  onSelectDetail: (detailScreen: string, item: UiListItem) => void;
  selectedDetailId: string | null;
  onSearchServer: (paramName: string, query: string) => void;
  onLoadMore: (targetListKey: string, cursor: string) => void;
  loadingMoreKey: string | null;
  paginationByList: Record<string, ListPaginationState>;
  onRefresh: () => void;
  onFormSuccess: (opts: {
    sheetInstance?: number;
    closeSheet: boolean;
    refresh: boolean;
    toast?: string;
    navigate?: { screen: string; params?: ScreenParams };
  }) => void;
  onCloseSheet?: () => void;
  sheetInstance?: number;
}

function ActionButton({
  action,
  busy,
  onClick,
  compact = false,
}: {
  action: UiAction;
  busy: boolean;
  onClick: () => void;
  compact?: boolean;
}) {
  const tone = "tone" in action ? action.tone : undefined;
  const disabled = busy || (action.type === "action" && action.disabled === true);
  const icon = desktopUiIcon(action.icon);
  const toneClass =
    tone === "danger" ? "hui-btn-danger" : tone === "info" || tone === "success" ? "hui-btn-accent" : "";
  return (
    <button
      type="button"
      className={`hui-btn ${compact ? "sm" : ""} ${toneClass}`}
      disabled={disabled}
      onClick={onClick}
    >
      {icon && <Icon name={icon} small />}
      <span>{action.label}</span>
    </button>
  );
}

function DeclarativeForm({
  form,
  defaultScreenId,
  api,
  onSuccess,
  onRefresh,
  onCancel,
  inSheet = false,
  sheetInstance,
}: {
  form: UiFormNode;
  defaultScreenId: string;
  api: ShellApi;
  onSuccess: ActionHandlers["onFormSuccess"];
  onRefresh?: () => void;
  onCancel?: () => void;
  inSheet?: boolean;
  sheetInstance?: number;
}) {
  const [draft, setDraft] = useState<Record<string, UiFieldValue>>(() => initialFormValues(form));
  const latestFormRef = useRef<UiFormNode>(form);
  latestFormRef.current = form;
  // Pin hidden params (such as optimistic concurrency tokens) while the draft is dirty.
  const baseParamsRef = useRef<Record<string, unknown> | undefined>(form.params);
  const awaitingPostSaveRefreshRef = useRef(false);
  const dirtyRef = useRef<Set<string>>(new Set());
  const prevFormIdRef = useRef<string>(form.id);
  const submittingRef = useRef(false);
  const pendingReqRef = useRef<{ key: string; id: string } | null>(null);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [banner, setBanner] = useState<{ kind: "invalid" | "conflict" | "error"; message: string } | null>(null);
  const [submitting, setSubmitting] = useState(false);

  // Preserve dirty field edits and concurrency params when background `ui.render` updates this form.
  // When `form.params` changes while dirty (new revision or different record), freeze both params
  // and untouched fields so another record's values can never contaminate this draft.
  useEffect(() => {
    if (prevFormIdRef.current !== form.id) {
      prevFormIdRef.current = form.id;
      dirtyRef.current = new Set();
      baseParamsRef.current = form.params;
      awaitingPostSaveRefreshRef.current = false;
      pendingReqRef.current = null;
      setDraft(initialFormValues(form));
      setErrors({});
      setBanner(null);
      return;
    }
    if (awaitingPostSaveRefreshRef.current) {
      awaitingPostSaveRefreshRef.current = false;
      baseParamsRef.current = form.params;
      setDraft((prev) => mergeFormDraft(prev, dirtyRef.current, form));
      return;
    }
    if (dirtyRef.current.size === 0) {
      baseParamsRef.current = form.params;
      setDraft((prev) => mergeFormDraft(prev, dirtyRef.current, form));
      return;
    }
    if (stableParamsKey(form.params) === stableParamsKey(baseParamsRef.current)) {
      setDraft((prev) => mergeFormDraft(prev, dirtyRef.current, form));
    }
  }, [form]);

  const reloadLatest = () => {
    const latest = latestFormRef.current;
    dirtyRef.current = new Set();
    awaitingPostSaveRefreshRef.current = false;
    baseParamsRef.current = latest.params;
    pendingReqRef.current = null;
    setDraft(initialFormValues(latest));
    setErrors({});
    setBanner(null);
    onRefresh?.();
  };

  const setField = (name: string, value: UiFieldValue) => {
    dirtyRef.current.add(name);
    pendingReqRef.current = null;
    setDraft((prev) => ({ ...prev, [name]: value }));
    setErrors((prev) => {
      if (!Object.prototype.hasOwnProperty.call(prev, name)) return prev;
      const next = { ...prev };
      delete next[name];
      return next;
    });
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (api.state.server.kind !== "connected") return;
    // Synchronous guard prevents duplicate submissions before React commits `submitting`.
    if (submittingRef.current) return;
    const localErrors = validateFormLocally(form, draft);
    if (Object.keys(localErrors).length > 0) {
      setErrors(localErrors);
      setBanner(null);
      return;
    }
    const submitParams = buildFormSubmitParams(form, draft, baseParamsRef.current);
    const submitKey = `${form.screen ?? defaultScreenId}:${form.action}:${JSON.stringify(submitParams)}`;
    const reqId =
      pendingReqRef.current && pendingReqRef.current.key === submitKey
        ? pendingReqRef.current.id
        : makeRequestId();
    pendingReqRef.current = { key: submitKey, id: reqId };

    submittingRef.current = true;
    setSubmitting(true);
    setErrors({});
    setBanner(null);
    try {
      const raw = await api.bridge.invoke(
        "ui.action",
        {
          screen: form.screen ?? defaultScreenId,
          action: form.action,
          params: submitParams,
          request_id: reqId,
        },
        { timeoutMs: ACTION_TIMEOUT_MS },
      );
      const outcome = parseUiActionOutcome(raw);
      if (!outcome) {
        setBanner({ kind: "error", message: "Unexpected response from server." });
        return;
      }
      // Definite server outcome received -> rotate request_id for any future submission.
      pendingReqRef.current = null;
      if (outcome.status === "ok") {
        const shouldRefresh = outcome.refresh !== false;
        dirtyRef.current = new Set();
        if (shouldRefresh) {
          // Wait for the post-save refresh to deliver the new revision & defaults instead of
          // flashing stale pre-save values or re-pinning the old concurrency token.
          awaitingPostSaveRefreshRef.current = true;
        } else {
          const latest = latestFormRef.current;
          baseParamsRef.current = latest.params;
          setDraft(initialFormValues(latest));
        }
        onSuccess({
          sheetInstance,
          closeSheet: outcome.close_sheet ?? inSheet,
          refresh: shouldRefresh,
          toast: outcome.toast,
          navigate: outcome.navigate,
        });
        return;
      }
      if (outcome.status === "invalid") {
        setErrors(outcome.errors);
        setBanner(outcome.message ? { kind: "invalid", message: outcome.message } : null);
        return;
      }
      if (outcome.status === "conflict") {
        if (outcome.errors) setErrors(outcome.errors);
        setBanner({ kind: "conflict", message: outcome.message });
      }
    } catch (err) {
      // Definite server error rotates request_id; uncertain transport error retains it for idempotent retry.
      if (isDefiniteServerError(err)) pendingReqRef.current = null;
      setBanner({ kind: "error", message: err instanceof Error ? err.message : String(err) });
    } finally {
      submittingRef.current = false;
      setSubmitting(false);
    }
  };

  return (
    <form className="hui-form" onSubmit={(e) => void handleSubmit(e)} noValidate>
      {form.title && <h3 className="hui-form-title">{form.title}</h3>}
      {banner && (
        <div className={`hui-callout tone-${banner.kind === "conflict" ? "warning" : "danger"}`} role="alert">
          <div className="hui-callout-body">{banner.message}</div>
          {banner.kind === "conflict" && (
            <div className="hui-actions">
              <button type="button" className="hui-btn sm" disabled={submitting} onClick={reloadLatest}>
                Reload latest
              </button>
            </div>
          )}
        </div>
      )}
      {form.fields.map((field) => (
        <FormFieldRow
          key={field.name}
          formId={form.id}
          field={field}
          value={draft[field.name]}
          error={errors[field.name]}
          disabled={submitting}
          onChange={(v) => setField(field.name, v)}
        />
      ))}
      <div className="hui-form-actions">
        {onCancel && (
          <button type="button" className="hui-btn" disabled={submitting} onClick={onCancel}>
            {form.cancel_label ?? "Cancel"}
          </button>
        )}
        <button
          type="submit"
          className={`hui-btn ${form.tone === "danger" ? "hui-btn-danger" : "hui-btn-accent"}`}
          disabled={submitting}
        >
          {submitting ? "Saving…" : (form.submit_label ?? "Save")}
        </button>
      </div>
    </form>
  );
}

function FormFieldRow({
  formId,
  field,
  value,
  error,
  disabled,
  onChange,
}: {
  formId: string;
  field: UiField;
  value: UiFieldValue;
  error?: string;
  disabled: boolean;
  onChange: (value: UiFieldValue) => void;
}) {
  const inputId = `hui-${formId}-${field.name}`;
  return (
    <div className="hui-field">
      {field.type !== "toggle" && (
        <label className="hui-label" htmlFor={inputId}>
          {field.label}
          {field.required && <span className="hui-req"> *</span>}
        </label>
      )}
      {field.type === "text" && (
        <input
          id={inputId}
          type="text"
          className="hui-input"
          value={value == null ? "" : String(value)}
          placeholder={field.placeholder}
          disabled={disabled}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
      {field.type === "textarea" && (
        <textarea
          id={inputId}
          className="hui-input hui-textarea"
          rows={4}
          value={value == null ? "" : String(value)}
          placeholder={field.placeholder}
          disabled={disabled}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
      {field.type === "number" && (
        <input
          id={inputId}
          type="number"
          className="hui-input"
          value={value == null ? "" : String(value)}
          placeholder={field.placeholder}
          min={field.min}
          max={field.max}
          step={field.step}
          disabled={disabled}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
      {field.type === "date" && (
        <input
          id={inputId}
          type="date"
          className="hui-input"
          value={value == null ? "" : String(value)}
          disabled={disabled}
          onChange={(e) => onChange(e.target.value)}
        />
      )}
      {field.type === "select" && (
        <select
          id={inputId}
          className="hui-input"
          value={value == null ? "" : String(value)}
          disabled={disabled}
          onChange={(e) => onChange(e.target.value)}
        >
          {(field.options ?? []).map((opt) => (
            <option key={opt.value} value={opt.value}>
              {opt.label}
            </option>
          ))}
        </select>
      )}
      {field.type === "segmented" && (
        <div className="hui-segmented" role="radiogroup" aria-label={field.label}>
          {(field.options ?? []).map((opt) => {
            const selected = String(value ?? "") === opt.value;
            return (
              <button
                key={opt.value}
                type="button"
                role="radio"
                aria-checked={selected}
                className={`hui-seg-btn ${selected ? "on" : ""}`}
                disabled={disabled}
                onClick={() => onChange(opt.value)}
              >
                {opt.label}
              </button>
            );
          })}
        </div>
      )}
      {field.type === "toggle" && (
        <label className="hui-toggle" htmlFor={inputId}>
          <input
            id={inputId}
            type="checkbox"
            checked={Boolean(value)}
            disabled={disabled}
            onChange={(e) => onChange(e.target.checked)}
          />
          <span>{field.label}</span>
        </label>
      )}
      {field.help && !error && <div className="hui-help">{field.help}</div>}
      {error && (
        <div className="hui-field-err" role="alert">
          {error}
        </div>
      )}
    </div>
  );
}

function ListBlock({
  node,
  nodePath,
  ctx,
}: {
  node: UiListNode;
  nodePath: string;
  ctx: ActionHandlers;
}) {
  const key = listKeyOf(node, nodePath);
  const [localQuery, setLocalQuery] = useState(node.search_query ?? "");
  const userEditedRef = useRef(false);
  // Once a searchable list has been seen with a `next` cursor, latch server-search mode so
  // clearing a single-page search result still queries the server for the full list.
  const latchedServerSearchRef = useRef(Boolean(node.search_param || (node.searchable && node.next)));
  if (node.search_param || (node.searchable && node.next)) {
    latchedServerSearchRef.current = true;
  }
  const serverSearch = latchedServerSearchRef.current;
  const searchTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  useEffect(() => {
    if (!userEditedRef.current && typeof node.search_query === "string") {
      setLocalQuery(node.search_query);
    }
  }, [node.search_query]);

  useEffect(
    () => () => {
      if (searchTimerRef.current) clearTimeout(searchTimerRef.current);
    },
    [],
  );

  const pageState = Object.prototype.hasOwnProperty.call(ctx.paginationByList, key)
    ? ctx.paginationByList[key]
    : undefined;

  const combinedItems = useMemo(() => {
    const extra = pageState?.items ?? [];
    if (extra.length === 0) return node.items;
    const seen = new Set(node.items.map((i) => i.id));
    return [...node.items, ...extra.filter((i) => !seen.has(i.id))];
  }, [node.items, pageState?.items]);

  const visibleItems = useMemo(
    () => (node.searchable && !serverSearch ? filterListItems(combinedItems, localQuery) : combinedItems),
    [node.searchable, serverSearch, combinedItems, localQuery],
  );

  const nextCursor = pageState ? pageState.next : (node.next ?? null);
  const isLoadingThisList = ctx.loadingMoreKey === key;

  const handleQueryChange = (val: string) => {
    userEditedRef.current = true;
    setLocalQuery(val);
    if (!serverSearch) return;
    if (searchTimerRef.current) clearTimeout(searchTimerRef.current);
    searchTimerRef.current = setTimeout(() => {
      ctx.onSearchServer(node.search_param ?? "q", val);
    }, 150);
  };

  return (
    <div className="hui-list-wrap" data-list-key={key}>
      {node.searchable && (
        <div className="hui-search">
          <Icon name="search" small />
          <input
            type="search"
            className="hui-search-input"
            aria-label="Search"
            placeholder="Search…"
            value={localQuery}
            onChange={(e) => handleQueryChange(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter" && serverSearch) {
                if (searchTimerRef.current) clearTimeout(searchTimerRef.current);
                ctx.onSearchServer(node.search_param ?? "q", localQuery);
              }
            }}
          />
        </div>
      )}

      {visibleItems.length === 0 ? (
        <div className="hui-empty">
          <div className="hui-empty-title">{node.empty_title ?? "Nothing here yet"}</div>
          {node.empty_body && <div className="hui-empty-body">{node.empty_body}</div>}
          {node.actions && node.actions.length > 0 && (
            <div className="hui-actions">
              {node.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={ctx.busy} onClick={() => ctx.onAction(a, nodePath, i)} />
              ))}
            </div>
          )}
        </div>
      ) : (
        <ul className="hui-list" role="list">
          {visibleItems.map((item) => {
            const clickable = Boolean(node.detail_screen);
            const selected = clickable && ctx.selectedDetailId === item.id;
            const icon = desktopUiIcon(item.icon);
            return (
              <li key={item.id} className={`hui-row ${selected ? "selected" : ""}`}>
                {clickable ? (
                  <button
                    type="button"
                    className="hui-row-main"
                    aria-current={selected ? "true" : undefined}
                    onClick={() => ctx.onSelectDetail(node.detail_screen!, item)}
                  >
                    {icon && <Icon name={icon} small />}
                    <span className="hui-row-text">
                      <span className="hui-row-title">{item.title}</span>
                      {item.subtitle && <span className="hui-row-sub">{item.subtitle}</span>}
                    </span>
                    {item.badge != null && <span className="hui-badge">{item.badge}</span>}
                    {item.meta && <span className="hui-row-meta">{item.meta}</span>}
                  </button>
                ) : (
                  <div className="hui-row-main static">
                    {icon && <Icon name={icon} small />}
                    <span className="hui-row-text">
                      <span className="hui-row-title">{item.title}</span>
                      {item.subtitle && <span className="hui-row-sub">{item.subtitle}</span>}
                    </span>
                    {item.badge != null && <span className="hui-badge">{item.badge}</span>}
                    {item.meta && <span className="hui-row-meta">{item.meta}</span>}
                  </div>
                )}
                {item.actions && item.actions.length > 0 && (
                  <div className="hui-row-actions">
                    {item.actions.map((a, idx) => (
                      <ActionButton
                        key={idx}
                        action={a}
                        busy={ctx.busy}
                        compact
                        onClick={() => ctx.onAction(a, `${key}:item:${item.id}`, idx)}
                      />
                    ))}
                  </div>
                )}
              </li>
            );
          })}
        </ul>
      )}

      {nextCursor && (
        <div className="hui-more">
          <button
            type="button"
            className="hui-btn"
            disabled={isLoadingThisList || ctx.rendering || ctx.queryMismatch || ctx.loadingMoreKey !== null}
            onClick={() => ctx.onLoadMore(key, nextCursor)}
          >
            {isLoadingThisList ? "Loading…" : "Load more"}
          </button>
        </div>
      )}
    </div>
  );
}

function RenderNode({
  node,
  nodePath,
  ctx,
}: {
  node: UiNode;
  nodePath: string;
  ctx: ActionHandlers;
}) {
  switch (node.type) {
    case "section": {
      const sec = node as Extract<UiNode, { type: "section" }>;
      return (
        <section className="hui-section">
          <div className="hui-section-head">
            <div>
              <h2 className="hui-section-title">{sec.title}</h2>
              {sec.subtitle && <p className="hui-subtitle">{sec.subtitle}</p>}
            </div>
            {sec.actions && sec.actions.length > 0 && (
              <div className="hui-actions">
                {sec.actions.map((a, i) => (
                  <ActionButton key={i} action={a} busy={ctx.busy} onClick={() => ctx.onAction(a, nodePath, i)} />
                ))}
              </div>
            )}
          </div>
          <div className="hui-stack">
            {sec.children.map((child, i) => (
              <RenderNode
                key={(child as { id?: string }).id ?? i}
                node={child}
                nodePath={`${nodePath}/${nodePathSegment(child, i)}`}
                ctx={ctx}
              />
            ))}
          </div>
        </section>
      );
    }

    case "list":
      return <ListBlock node={node as UiListNode} nodePath={nodePath} ctx={ctx} />;

    case "form":
      return (
        <DeclarativeForm
          form={node as UiFormNode}
          defaultScreenId={ctx.screenId}
          api={ctx.api}
          onSuccess={ctx.onFormSuccess}
          onRefresh={ctx.onRefresh}
          onCancel={ctx.onCloseSheet}
          inSheet={Boolean(ctx.onCloseSheet)}
          sheetInstance={ctx.sheetInstance}
        />
      );

    case "stat": {
      const stat = node as Extract<UiNode, { type: "stat" }>;
      const icon = desktopUiIcon(stat.icon);
      return (
        <div className={`hui-stat tone-${stat.tone ?? "neutral"}`}>
          <div className="hui-stat-label">
            {icon && <Icon name={icon} small />}
            <span>{stat.label}</span>
          </div>
          <div className="hui-stat-value">{stat.value}</div>
          {stat.delta && <div className="hui-stat-delta">{stat.delta}</div>}
        </div>
      );
    }

    case "key_value": {
      const kv = node as Extract<UiNode, { type: "key_value" }>;
      return (
        <div className="hui-kv">
          {kv.title && <div className="hui-kv-title">{kv.title}</div>}
          <dl className="hui-kv-list">
            {kv.items.map((item, idx) => (
              <div key={idx} className="hui-kv-row">
                <dt>{item.label}</dt>
                <dd className={item.mono ? "mono" : ""}>{item.value}</dd>
              </div>
            ))}
          </dl>
        </div>
      );
    }

    case "markdown": {
      const md = node as Extract<UiNode, { type: "markdown" }>;
      return (
        <div className="hui-md">
          <Markdown source={md.text} />
        </div>
      );
    }

    case "callout": {
      const callout = node as Extract<UiNode, { type: "callout" }>;
      return (
        <div className={`hui-callout tone-${callout.tone ?? "info"}`}>
          <div className="hui-callout-title">{callout.title}</div>
          <div className="hui-callout-body">{callout.body}</div>
          {callout.actions && callout.actions.length > 0 && (
            <div className="hui-actions">
              {callout.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={ctx.busy} compact onClick={() => ctx.onAction(a, nodePath, i)} />
              ))}
            </div>
          )}
        </div>
      );
    }

    case "empty": {
      const empty = node as Extract<UiNode, { type: "empty" }>;
      const icon = desktopUiIcon(empty.icon);
      return (
        <div className="hui-empty">
          {icon && <Icon name={icon} />}
          <div className="hui-empty-title">{empty.title}</div>
          {empty.body && <div className="hui-empty-body">{empty.body}</div>}
          {empty.actions && empty.actions.length > 0 && (
            <div className="hui-actions">
              {empty.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={ctx.busy} onClick={() => ctx.onAction(a, nodePath, i)} />
              ))}
            </div>
          )}
        </div>
      );
    }

    default:
      return <div className="hui-fallback">{resolveUiFallbackText(node)}</div>;
  }
}

function SheetDialog({
  sheet,
  sheetKey,
  sheetInstance,
  dismissEnabled,
  ctx,
  onClose,
}: {
  sheet: UiSheetAction;
  sheetKey: string;
  sheetInstance: number;
  dismissEnabled: boolean;
  ctx: ActionHandlers;
  onClose: () => void;
}) {
  const ref = useDismiss<HTMLDivElement>(dismissEnabled, onClose);
  return (
    <div className="hui-modal-backdrop" role="presentation">
      <div ref={ref} className="hui-modal" role="dialog" aria-modal="true" aria-label={sheet.title ?? sheet.label}>
        <div className="hui-modal-head">
          <h3>{sheet.title ?? sheet.label}</h3>
          <button type="button" className="ib sm" aria-label="Close" onClick={onClose}>
            <Icon name="x" small />
          </button>
        </div>
        <div className="hui-modal-body">
          <RenderNode
            node={sheet.content}
            nodePath={sheetContentPath(sheetKey)}
            ctx={{ ...ctx, onCloseSheet: onClose, sheetInstance }}
          />
        </div>
      </div>
    </div>
  );
}

function ConfirmDialog({
  confirm,
  busy,
  dismissEnabled,
  onCancel,
  onConfirm,
}: {
  confirm: UiConfirm;
  busy: boolean;
  dismissEnabled: boolean;
  onCancel: () => void;
  onConfirm: () => void;
}) {
  const ref = useDismiss<HTMLDivElement>(dismissEnabled, onCancel);
  return (
    <div className="hui-modal-backdrop hui-confirm-backdrop" role="presentation">
      <div ref={ref} className="hui-modal hui-confirm" role="alertdialog" aria-modal="true" aria-label={confirm.title}>
        <div className="hui-modal-head">
          <h3>{confirm.title}</h3>
        </div>
        {confirm.body && <p className="hui-modal-text">{confirm.body}</p>}
        <div className="hui-form-actions">
          <button type="button" className="hui-btn" disabled={busy} onClick={onCancel}>
            Cancel
          </button>
          <button
            type="button"
            className={`hui-btn ${confirm.tone === "danger" ? "hui-btn-danger" : "hui-btn-accent"}`}
            disabled={busy}
            onClick={onConfirm}
          >
            {confirm.confirm_label ?? "Confirm"}
          </button>
        </div>
      </div>
    </div>
  );
}

export function DeclarativeScreenView({
  screenId,
  initialTopics,
  getScreenTopics,
  api,
  paramsOverride,
  embedded = false,
  onCloseEmbedded,
}: {
  screenId: string;
  initialTopics: readonly string[];
  getScreenTopics?: (id: string) => readonly string[];
  api: ShellApi;
  paramsOverride?: ScreenParams;
  embedded?: boolean;
  onCloseEmbedded?: () => void;
}) {
  const routeParams = embedded ? paramsOverride : api.route?.params;
  const routeParamsKey = stableParamsKey(routeParams);

  const [reply, setReply] = useState<UiRenderReply | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [rendering, setRendering] = useState(false);
  const [queryOverride, setQueryOverride] = useState<Record<string, string>>({});
  const [paginationByList, setPaginationByList] = useState<Record<string, ListPaginationState>>({});
  const [loadingMoreKey, setLoadingMoreKey] = useState<string | null>(null);
  const [queryMismatch, setQueryMismatch] = useState(false);
  const [activeSheetRefState, setActiveSheetRefState] = useState<{
    key: string;
    instance: number;
    snapshot: UiSheetAction;
  } | null>(null);
  const [pendingConfirm, setPendingConfirm] = useState<UiActionCall | null>(null);
  const [actionBusy, setActionBusy] = useState(false);
  const [detailTarget, setDetailTarget] = useState<{ screen: string; itemId: string; params: ScreenParams } | null>(
    null,
  );

  const connected = api.state.server.kind === "connected";
  const connectedRef = useRef(connected);
  connectedRef.current = connected;

  // Refs for latest params/query, coalesced single-flight rendering, and sheet/action guards.
  const mountedRef = useRef(true);
  const retryTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const retryDelayRef = useRef(INITIAL_RENDER_RETRY_MS);
  const clearRetryTimer = useCallback(() => {
    if (retryTimerRef.current !== null) {
      clearTimeout(retryTimerRef.current);
      retryTimerRef.current = null;
    }
  }, []);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      clearRetryTimer();
    };
  }, [clearRetryTimer]);

  const routeParamsRef = useRef(routeParams);
  routeParamsRef.current = routeParams;
  const queryOverrideRef = useRef(queryOverride);
  queryOverrideRef.current = queryOverride;
  const paginationByListRef = useRef(paginationByList);
  paginationByListRef.current = paginationByList;
  const activeSheetStateRef = useRef(activeSheetRefState);
  activeSheetStateRef.current = activeSheetRefState;
  const sheetInstanceCounterRef = useRef(0);
  const actionBusyRef = useRef(false);
  const pendingActionReqRef = useRef<{ key: string; id: string } | null>(null);

  const queryVersionRef = useRef(0);
  const renderGenRef = useRef(0);
  const renderedParamsRef = useRef<Record<string, unknown>>({});
  const renderedQueryKeyRef = useRef<string | null>(null);
  const inFlightRef = useRef(false);
  const dirtyRef = useRef(false);

  const queryKey = stableParamsKey(queryOverride);
  const baseTopics = reply?.topics ?? (getScreenTopics ? getScreenTopics(screenId) : initialTopics);
  const subscribedTopics = useMemo(
    () => Array.from(new Set(["helyx.product", ...baseTopics])),
    [baseTopics],
  );
  const topicsKey = subscribedTopics.join("\u0000");
  const prevSubscribedTopicsRef = useRef<Set<string>>(new Set(subscribedTopics));

  const drainRender = useCallback(async () => {
    if (!mountedRef.current) return;
    clearRetryTimer();
    if (inFlightRef.current) {
      dirtyRef.current = true;
      return;
    }
    inFlightRef.current = true;
    setRendering(true);
    try {
      do {
        dirtyRef.current = false;
        const myQueryVersion = queryVersionRef.current;
        const params = mergeParams(routeParamsRef.current, queryOverrideRef.current);
        const appliedQueryKey = stableParamsKey(queryOverrideRef.current);
        try {
          const raw = await api.bridge.invoke(
            "ui.render",
            { screen: screenId, params },
            { timeoutMs: RENDER_TIMEOUT_MS },
          );
          if (!mountedRef.current) return;
          if (myQueryVersion !== queryVersionRef.current) {
            dirtyRef.current = true;
            continue;
          }
          const parsed = parseUiRenderReply(raw);
          if (!parsed) {
            setError("Unsupported screen payload.");
            setLoading(false);
            continue;
          }
          retryDelayRef.current = INITIAL_RENDER_RETRY_MS;
          renderGenRef.current += 1;
          renderedParamsRef.current = params;
          renderedQueryKeyRef.current = appliedQueryKey;
          setQueryMismatch(false);
          setReply(parsed);
          setPaginationByList({});
          setError(null);
          setLoading(false);
        } catch (err) {
          if (!mountedRef.current) return;
          if (myQueryVersion !== queryVersionRef.current) {
            dirtyRef.current = true;
            continue;
          }
          setError(err instanceof Error ? err.message : String(err));
          setLoading(false);
          if (!isDefiniteServerError(err) && !dirtyRef.current && mountedRef.current) {
            const delay = retryDelayRef.current;
            retryDelayRef.current = Math.min(delay * 2, MAX_RENDER_RETRY_MS);
            clearRetryTimer();
            retryTimerRef.current = setTimeout(() => {
              retryTimerRef.current = null;
              void drainRender();
            }, delay);
          }
        }
      } while (dirtyRef.current && mountedRef.current);
    } finally {
      inFlightRef.current = false;
      if (mountedRef.current) setRendering(false);
    }
  }, [api.bridge, screenId, clearRetryTimer]);

  useEffect(() => {
    queryVersionRef.current += 1;
    renderGenRef.current += 1;
    retryDelayRef.current = INITIAL_RENDER_RETRY_MS;
    clearRetryTimer();
    setPaginationByList({});
    setQueryMismatch(renderedQueryKeyRef.current !== null && renderedQueryKeyRef.current !== queryKey);
    setLoading((prev) => (reply === null ? true : prev));
    void drainRender();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [screenId, routeParamsKey, queryKey, drainRender, clearRetryTimer]);

  useEffect(() => {
    const prev = prevSubscribedTopicsRef.current;
    const hasNewTopic = subscribedTopics.some((t) => !prev.has(t));
    prevSubscribedTopicsRef.current = new Set(subscribedTopics);
    const unsub = api.subscribeChanges(subscribedTopics, () => {
      void drainRender();
    });
    // Catch up once when a reload introduces a new topic so updates during the reload
    // render window cannot be missed before the new subscription is registered.
    if (hasNewTopic) void drainRender();
    return unsub;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [api.subscribeChanges, topicsKey, drainRender]);

  // Resolve the active sheet live by exact origin key across the tree and paginated pages,
  // falling back to its captured snapshot if missing or if its form ID changed.
  const liveSheet = useMemo(() => {
    if (!activeSheetRefState || !reply) return null;
    return findSheetByKey(reply.tree, activeSheetRefState.key, paginationByList);
  }, [activeSheetRefState, reply, paginationByList]);

  const resolvedSheet = useMemo(() => {
    if (!activeSheetRefState) return null;
    if (
      liveSheet &&
      activeSheetRefState.snapshot.content.type === "form" &&
      (liveSheet.content.type !== "form" ||
        (liveSheet.content as UiFormNode).id !== (activeSheetRefState.snapshot.content as UiFormNode).id)
    ) {
      return activeSheetRefState.snapshot;
    }
    return liveSheet ?? activeSheetRefState.snapshot;
  }, [activeSheetRefState, liveSheet]);

  const executeActionCall = useCallback(
    async (act: UiActionCall) => {
      if (!connectedRef.current || actionBusyRef.current) return;
      const startSheetInstance = activeSheetStateRef.current?.instance;
      const targetScreen = act.screen ?? screenId;
      const actionKey = `${targetScreen}:${act.action}:${JSON.stringify(act.params ?? {})}`;
      const reqId =
        pendingActionReqRef.current && pendingActionReqRef.current.key === actionKey
          ? pendingActionReqRef.current.id
          : makeRequestId();
      pendingActionReqRef.current = { key: actionKey, id: reqId };

      actionBusyRef.current = true;
      setActionBusy(true);
      try {
        const raw = await api.bridge.invoke(
          "ui.action",
          {
            screen: targetScreen,
            action: act.action,
            params: act.params ?? {},
            request_id: reqId,
          },
          { timeoutMs: ACTION_TIMEOUT_MS },
        );
        const outcome = parseUiActionOutcome(raw);
        if (!outcome) {
          api.toast("Unexpected action response.");
          return;
        }
        pendingActionReqRef.current = null;
        if (outcome.status === "ok") {
          const ownsClose =
            outcome.close_sheet === true &&
            startSheetInstance !== undefined &&
            activeSheetStateRef.current?.instance === startSheetInstance;
          const ownsRoute =
            mountedRef.current &&
            (startSheetInstance !== undefined
              ? activeSheetStateRef.current?.instance === startSheetInstance
              : activeSheetStateRef.current === null);
          if (ownsClose) setActiveSheetRefState(null);
          if (ownsRoute) {
            if (outcome.toast) api.toast(outcome.toast);
            if (outcome.navigate) api.openScreen(outcome.navigate.screen, outcome.navigate.params);
          }
          if (outcome.refresh !== false && mountedRef.current) void drainRender();
        } else if (outcome.status === "conflict") {
          api.toast(outcome.message);
        } else if (outcome.status === "invalid") {
          const first = Object.values(outcome.errors)[0];
          api.toast(outcome.message ?? first ?? "Invalid action input.");
        }
      } catch (err) {
        if (isDefiniteServerError(err)) pendingActionReqRef.current = null;
        api.toast(err instanceof Error ? err.message : String(err));
      } finally {
        actionBusyRef.current = false;
        if (mountedRef.current) setActionBusy(false);
      }
    },
    [api, screenId, drainRender],
  );

  const handleAction = useCallback(
    (act: UiAction, ownerPath: string, actionIndex: number) => {
      if (!connectedRef.current && act.type !== "copy" && act.type !== "open_url") return;
      switch (act.type) {
        case "action":
          if (act.confirm) {
            setPendingConfirm(act);
          } else {
            void executeActionCall(act);
          }
          return;
        case "navigate":
          api.openScreen(act.screen, act.params);
          return;
        case "sheet": {
          const instance = ++sheetInstanceCounterRef.current;
          setActiveSheetRefState({
            key: sheetActionKey(ownerPath, actionIndex, act.id),
            instance,
            snapshot: act,
          });
          return;
        }
        case "open_chat":
          api.openChat({ prompt: act.prompt, newThread: act.new_thread });
          return;
        case "copy":
          void copyText(act.text).then(
            () => api.toast(act.toast ?? "Copied"),
            () => api.toast("Could not copy to clipboard."),
          );
          return;
        case "open_url":
          if (!isSafeExternalUrl(act.url)) {
            api.toast("Blocked unsafe URL.");
            return;
          }
          if (api.bridge.openExternalUrl) {
            void api.bridge.openExternalUrl(act.url).catch((err) => {
              api.toast(err instanceof Error ? err.message : "Could not open URL.");
            });
          } else {
            window.open(act.url, "_blank", "noopener,noreferrer");
          }
          return;
      }
    },
    [api, executeActionCall],
  );

  const handleLoadMore = useCallback(
    async (targetListKey: string, cursor: string) => {
      if (!connectedRef.current || loadingMoreKey !== null || inFlightRef.current || queryMismatch) return;
      const myRenderGen = renderGenRef.current;
      const myQueryVersion = queryVersionRef.current;
      setLoadingMoreKey(targetListKey);
      try {
        const params = { ...renderedParamsRef.current, cursor };
        const raw = await api.bridge.invoke(
          "ui.render",
          { screen: screenId, params },
          { timeoutMs: RENDER_TIMEOUT_MS },
        );
        if (
          !mountedRef.current ||
          myRenderGen !== renderGenRef.current ||
          myQueryVersion !== queryVersionRef.current
        ) {
          return;
        }
        const parsed = parseUiRenderReply(raw);
        if (!parsed) return;
        const nextList = findListByKey(parsed.tree, targetListKey, paginationByListRef.current);
        if (nextList) {
          setPaginationByList((prev) => {
            const existing = prev[targetListKey]?.items ?? [];
            const seen = new Set(existing.map((i) => i.id));
            return {
              ...prev,
              [targetListKey]: {
                items: [...existing, ...nextList.items.filter((i) => !seen.has(i.id))],
                next: nextList.next ?? null,
              },
            };
          });
        }
      } catch (err) {
        api.toast(err instanceof Error ? err.message : String(err));
      } finally {
        if (mountedRef.current) setLoadingMoreKey(null);
      }
    },
    [loadingMoreKey, queryMismatch, api, screenId],
  );

  if (loading && !reply) {
    return <div className="hui-loading">Loading…</div>;
  }

  if (error && !reply) {
    return (
      <div className="hui-screen">
        <div className="hui-callout tone-danger" role="alert">
          <div className="hui-callout-title">Could not load screen</div>
          <div className="hui-callout-body">{error}</div>
          <div className="hui-actions">
            <button type="button" className="hui-btn" onClick={() => void drainRender()}>
              Retry
            </button>
          </div>
        </div>
      </div>
    );
  }

  if (!reply) return null;

  const { tree } = reply;
  const ctx: ActionHandlers = {
    screenId,
    api,
    busy: actionBusy,
    rendering,
    queryMismatch,
    onAction: handleAction,
    onSelectDetail: (detailScreen, item) => {
      const params: ScreenParams = item.params ?? { id: item.id };
      if (embedded) {
        api.openScreen(detailScreen, params);
      } else {
        setDetailTarget({ screen: detailScreen, itemId: item.id, params });
      }
    },
    selectedDetailId: detailTarget?.itemId ?? null,
    onSearchServer: (paramName, query) => {
      setQueryOverride((prev) => ({ ...prev, [paramName]: query }));
    },
    onLoadMore: (listKey, cursor) => void handleLoadMore(listKey, cursor),
    loadingMoreKey,
    paginationByList,
    onRefresh: () => void drainRender(),
    onFormSuccess: ({ sheetInstance, closeSheet, refresh, toast, navigate }) => {
      const ownsClose =
        closeSheet &&
        sheetInstance !== undefined &&
        activeSheetStateRef.current?.instance === sheetInstance;
      const ownsRoute =
        mountedRef.current &&
        (sheetInstance !== undefined
          ? activeSheetStateRef.current?.instance === sheetInstance
          : activeSheetStateRef.current === null);
      if (ownsClose) setActiveSheetRefState(null);
      if (ownsRoute) {
        if (toast) api.toast(toast);
        if (navigate) api.openScreen(navigate.screen, navigate.params);
      }
      if (refresh && mountedRef.current) void drainRender();
    },
  };

  const mainPane = (
    <div className={`hui-screen ${embedded ? "embedded" : ""}`}>
      <header className="hui-header">
        <div className="hui-header-text">
          <h1 className="hui-title">{tree.title}</h1>
          {tree.subtitle && <p className="hui-subtitle">{tree.subtitle}</p>}
        </div>
        <div className="hui-actions">
          {tree.actions?.map((a, i) => (
            <ActionButton key={i} action={a} busy={actionBusy} onClick={() => handleAction(a, "root", i)} />
          ))}
          {embedded && onCloseEmbedded && (
            <button type="button" className="ib sm" aria-label="Close detail" onClick={onCloseEmbedded}>
              <Icon name="x" small />
            </button>
          )}
        </div>
      </header>
      {error && (
        <div className="hui-callout tone-warning" role="alert">
          <div className="hui-callout-body">{error}</div>
        </div>
      )}
      <div className="hui-stack">
        {tree.children.map((child, idx) => (
          <RenderNode
            key={(child as { id?: string }).id ?? idx}
            node={child}
            nodePath={`root/${nodePathSegment(child, idx)}`}
            ctx={ctx}
          />
        ))}
      </div>
    </div>
  );

  return (
    <div className={detailTarget && !embedded ? "hui-split" : "hui-host"}>
      <div className="hui-pane-main">{mainPane}</div>
      {detailTarget && !embedded && (
        <div className="hui-pane-detail">
          <DeclarativeScreenView
            key={`${detailTarget.screen}:${stableParamsKey(detailTarget.params)}`}
            screenId={detailTarget.screen}
            initialTopics={getScreenTopics ? getScreenTopics(detailTarget.screen) : []}
            getScreenTopics={getScreenTopics}
            api={api}
            paramsOverride={detailTarget.params}
            embedded
            onCloseEmbedded={() => setDetailTarget(null)}
          />
        </div>
      )}
      {activeSheetRefState && resolvedSheet && (
        <SheetDialog
          key={activeSheetRefState.instance}
          sheet={resolvedSheet}
          sheetKey={activeSheetRefState.key}
          sheetInstance={activeSheetRefState.instance}
          dismissEnabled={connected && pendingConfirm === null}
          ctx={ctx}
          onClose={() => setActiveSheetRefState(null)}
        />
      )}
      {pendingConfirm && pendingConfirm.confirm && (
        <ConfirmDialog
          confirm={pendingConfirm.confirm}
          busy={actionBusy}
          dismissEnabled={connected}
          onCancel={() => setPendingConfirm(null)}
          onConfirm={() => {
            const act = pendingConfirm;
            setPendingConfirm(null);
            void executeActionCall(act);
          }}
        />
      )}
    </div>
  );
}
