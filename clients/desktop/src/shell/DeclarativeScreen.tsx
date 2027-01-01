// Native Desktop renderer for declarative `Helyx.UI` v1 screens.
// Renders pure JSON trees from `ui.render` with `DESIGN.md` tokens, local form
// draft preservation across background refreshes, 2-pane master-detail split
// for `list.detail_screen`, and typed `ui.action` submission.

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { ScreenParams } from "../../../shared/screenNav";
import {
  buildFormSubmitParams,
  filterListItems,
  initialFormValues,
  isSafeExternalUrl,
  makeRequestId,
  mergeFormDraft,
  parseUiActionOutcome,
  parseUiRenderReply,
  validateFormLocally,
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
  type UiScreenMeta,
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
  onAction: (act: UiAction) => void;
  onSelectDetail: (detailScreen: string, item: UiListItem) => void;
  selectedDetailId: string | null;
  onSearchServer: (paramName: string, query: string) => void;
  onLoadMore: (cursor: string) => void;
  loadingMore: boolean;
  appendedItems: UiListItem[];
  nextCursorOverride?: string | null;
  onFormSuccess: (opts: { closeSheet: boolean; refresh: boolean; toast?: string; navigate?: { screen: string; params?: ScreenParams } }) => void;
  onCloseSheet?: () => void;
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
  onCancel,
  inSheet = false,
}: {
  form: UiFormNode;
  defaultScreenId: string;
  api: ShellApi;
  onSuccess: (opts: { closeSheet: boolean; refresh: boolean; toast?: string; navigate?: { screen: string; params?: ScreenParams } }) => void;
  onCancel?: () => void;
  inSheet?: boolean;
}) {
  const [draft, setDraft] = useState<Record<string, UiFieldValue>>(() => initialFormValues(form));
  const dirtyRef = useRef<Set<string>>(new Set());
  const prevFormIdRef = useRef<string>(form.id);
  const [errors, setErrors] = useState<Record<string, string>>({});
  const [banner, setBanner] = useState<{ kind: "invalid" | "conflict" | "error"; message: string } | null>(null);
  const [submitting, setSubmitting] = useState(false);

  // Preserve dirty field edits when background `ui.render` updates this form; reset on new form.id.
  useEffect(() => {
    if (prevFormIdRef.current !== form.id) {
      prevFormIdRef.current = form.id;
      dirtyRef.current = new Set();
      setDraft(initialFormValues(form));
      setErrors({});
      setBanner(null);
      return;
    }
    setDraft((prev) => mergeFormDraft(prev, dirtyRef.current, form));
  }, [form]);

  const setField = (name: string, value: UiFieldValue) => {
    dirtyRef.current.add(name);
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
    if (submitting) return;
    const localErrors = validateFormLocally(form, draft);
    if (Object.keys(localErrors).length > 0) {
      setErrors(localErrors);
      setBanner(null);
      return;
    }
    setSubmitting(true);
    setErrors({});
    setBanner(null);
    try {
      const raw = await api.bridge.invoke(
        "ui.action",
        {
          screen: form.screen ?? defaultScreenId,
          action: form.action,
          params: buildFormSubmitParams(form, draft),
          request_id: makeRequestId(),
        },
        { timeoutMs: ACTION_TIMEOUT_MS },
      );
      const outcome = parseUiActionOutcome(raw);
      if (!outcome) {
        setBanner({ kind: "error", message: "Unexpected response from server." });
        return;
      }
      if (outcome.status === "ok") {
        dirtyRef.current = new Set();
        setDraft(initialFormValues(form));
        onSuccess({
          closeSheet: outcome.close_sheet ?? inSheet,
          refresh: outcome.refresh !== false,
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
      setBanner({ kind: "error", message: err instanceof Error ? err.message : String(err) });
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <form className="hui-form" onSubmit={(e) => void handleSubmit(e)} noValidate>
      {form.title && <h3 className="hui-form-title">{form.title}</h3>}
      {banner && (
        <div className={`hui-callout tone-${banner.kind === "conflict" ? "warning" : "danger"}`} role="alert">
          <div className="hui-callout-body">{banner.message}</div>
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

function ListBlock({ node, ctx }: { node: UiListNode; ctx: ActionHandlers }) {
  const [localQuery, setLocalQuery] = useState(node.search_query ?? "");
  const serverSearch = Boolean(node.search_param || (node.searchable && node.next));
  const searchTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  useEffect(() => {
    if (typeof node.search_query === "string") setLocalQuery(node.search_query);
  }, [node.search_query]);

  useEffect(
    () => () => {
      if (searchTimerRef.current) clearTimeout(searchTimerRef.current);
    },
    [],
  );

  const combinedItems = useMemo(() => {
    if (ctx.appendedItems.length === 0) return node.items;
    const seen = new Set(node.items.map((i) => i.id));
    return [...node.items, ...ctx.appendedItems.filter((i) => !seen.has(i.id))];
  }, [node.items, ctx.appendedItems]);

  const visibleItems = useMemo(
    () => (node.searchable && !serverSearch ? filterListItems(combinedItems, localQuery) : combinedItems),
    [node.searchable, serverSearch, combinedItems, localQuery],
  );

  const nextCursor = ctx.nextCursorOverride !== undefined ? ctx.nextCursorOverride : node.next;

  const handleQueryChange = (val: string) => {
    setLocalQuery(val);
    if (!serverSearch) return;
    if (searchTimerRef.current) clearTimeout(searchTimerRef.current);
    searchTimerRef.current = setTimeout(() => {
      ctx.onSearchServer(node.search_param ?? "q", val);
    }, 150);
  };

  return (
    <div className="hui-list-wrap">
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
                <ActionButton key={i} action={a} busy={ctx.busy} onClick={() => ctx.onAction(a)} />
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
                      <ActionButton key={idx} action={a} busy={ctx.busy} compact onClick={() => ctx.onAction(a)} />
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
            disabled={ctx.loadingMore}
            onClick={() => ctx.onLoadMore(nextCursor)}
          >
            {ctx.loadingMore ? "Loading…" : "Load more"}
          </button>
        </div>
      )}
    </div>
  );
}

function RenderNode({ node, ctx }: { node: UiNode; ctx: ActionHandlers }) {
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
                  <ActionButton key={i} action={a} busy={ctx.busy} onClick={() => ctx.onAction(a)} />
                ))}
              </div>
            )}
          </div>
          <div className="hui-stack">
            {sec.children.map((child, i) => (
              <RenderNode key={(child as { id?: string }).id ?? i} node={child} ctx={ctx} />
            ))}
          </div>
        </section>
      );
    }

    case "list":
      return <ListBlock node={node as UiListNode} ctx={ctx} />;

    case "form":
      return (
        <DeclarativeForm
          form={node as UiFormNode}
          defaultScreenId={ctx.screenId}
          api={ctx.api}
          onSuccess={ctx.onFormSuccess}
          onCancel={ctx.onCloseSheet}
          inSheet={Boolean(ctx.onCloseSheet)}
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
                <ActionButton key={i} action={a} busy={ctx.busy} compact onClick={() => ctx.onAction(a)} />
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
                <ActionButton key={i} action={a} busy={ctx.busy} onClick={() => ctx.onAction(a)} />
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
  ctx,
  onClose,
}: {
  sheet: UiSheetAction;
  ctx: ActionHandlers;
  onClose: () => void;
}) {
  const ref = useDismiss<HTMLDivElement>(true, onClose);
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
          <RenderNode node={sheet.content} ctx={{ ...ctx, onCloseSheet: onClose }} />
        </div>
      </div>
    </div>
  );
}

function ConfirmDialog({
  confirm,
  busy,
  onCancel,
  onConfirm,
}: {
  confirm: UiConfirm;
  busy: boolean;
  onCancel: () => void;
  onConfirm: () => void;
}) {
  const ref = useDismiss<HTMLDivElement>(true, onCancel);
  return (
    <div className="hui-modal-backdrop" role="presentation">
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

function findFirstList(children: readonly UiNode[]): UiListNode | null {
  for (const child of children) {
    if (child.type === "list") return child as UiListNode;
    if (child.type === "section") {
      const nested = findFirstList((child as Extract<UiNode, { type: "section" }>).children);
      if (nested) return nested;
    }
  }
  return null;
}

export function DeclarativeScreenView({
  screenId,
  initialTopics,
  api,
  paramsOverride,
  embedded = false,
  onCloseEmbedded,
}: {
  screenId: string;
  initialTopics: readonly string[];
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
  const [queryOverride, setQueryOverride] = useState<Record<string, string>>({});
  const [appendedItems, setAppendedItems] = useState<UiListItem[]>([]);
  const [nextCursorOverride, setNextCursorOverride] = useState<string | null | undefined>(undefined);
  const [loadingMore, setLoadingMore] = useState(false);
  const [activeSheet, setActiveSheet] = useState<UiSheetAction | null>(null);
  const [pendingConfirm, setPendingConfirm] = useState<UiActionCall | null>(null);
  const [actionBusy, setActionBusy] = useState(false);
  const [detailTarget, setDetailTarget] = useState<{ screen: string; itemId: string; params: ScreenParams } | null>(null);

  const renderSeqRef = useRef(0);
  const queryKey = stableParamsKey(queryOverride);
  const topics = reply?.topics ?? initialTopics;
  const topicsKey = topics.join("\u0000");

  const fetchScreen = useCallback(async () => {
    const seq = ++renderSeqRef.current;
    try {
      const params = mergeParams(routeParams, queryOverride);
      const raw = await api.bridge.invoke(
        "ui.render",
        { screen: screenId, params },
        { timeoutMs: RENDER_TIMEOUT_MS },
      );
      if (seq !== renderSeqRef.current) return;
      const parsed = parseUiRenderReply(raw);
      if (!parsed) {
        setError("Unsupported screen payload.");
        setLoading(false);
        return;
      }
      setReply(parsed);
      setAppendedItems([]);
      setNextCursorOverride(undefined);
      setError(null);
      setLoading(false);
    } catch (err) {
      if (seq !== renderSeqRef.current) return;
      setError(err instanceof Error ? err.message : String(err));
      setLoading(false);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [api.bridge, screenId, routeParamsKey, queryKey]);

  useEffect(() => {
    setLoading(true);
    void fetchScreen();
  }, [fetchScreen]);

  useEffect(() => {
    if (topics.length === 0) return;
    return api.subscribeChanges(topics, () => {
      void fetchScreen();
    });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [api.subscribeChanges, topicsKey, fetchScreen]);

  // If the selected detail item disappears from the refreshed list, clear the right split pane.
  useEffect(() => {
    if (!detailTarget || !reply) return;
    const list = findFirstList(reply.tree.children);
    if (!list) return;
    const allIds = new Set([...list.items.map((i) => i.id), ...appendedItems.map((i) => i.id)]);
    if (!allIds.has(detailTarget.itemId)) setDetailTarget(null);
  }, [detailTarget, reply, appendedItems]);

  const executeActionCall = useCallback(
    async (act: UiActionCall) => {
      if (actionBusy) return;
      setActionBusy(true);
      try {
        const raw = await api.bridge.invoke(
          "ui.action",
          {
            screen: act.screen ?? screenId,
            action: act.action,
            params: act.params ?? {},
            request_id: makeRequestId(),
          },
          { timeoutMs: ACTION_TIMEOUT_MS },
        );
        const outcome = parseUiActionOutcome(raw);
        if (!outcome) {
          api.toast("Unexpected action response.");
          return;
        }
        if (outcome.status === "ok") {
          if (outcome.toast) api.toast(outcome.toast);
          if (outcome.close_sheet) setActiveSheet(null);
          if (outcome.navigate) api.openScreen(outcome.navigate.screen, outcome.navigate.params);
          if (outcome.refresh !== false) void fetchScreen();
        } else if (outcome.status === "conflict") {
          api.toast(outcome.message);
        } else if (outcome.status === "invalid") {
          const first = Object.values(outcome.errors)[0];
          api.toast(outcome.message ?? first ?? "Invalid action input.");
        }
      } catch (err) {
        api.toast(err instanceof Error ? err.message : String(err));
      } finally {
        setActionBusy(false);
      }
    },
    [actionBusy, api, screenId, fetchScreen],
  );

  const handleAction = useCallback(
    (act: UiAction) => {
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
        case "sheet":
          setActiveSheet(act);
          return;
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
          if (isSafeExternalUrl(act.url)) {
            window.open(act.url, "_blank", "noopener,noreferrer");
          } else {
            api.toast("Blocked unsafe URL.");
          }
          return;
      }
    },
    [api, executeActionCall],
  );

  const handleLoadMore = useCallback(
    async (cursor: string) => {
      if (loadingMore) return;
      const seq = renderSeqRef.current;
      setLoadingMore(true);
      try {
        const params = mergeParams(routeParams, { ...queryOverride, cursor });
        const raw = await api.bridge.invoke(
          "ui.render",
          { screen: screenId, params },
          { timeoutMs: RENDER_TIMEOUT_MS },
        );
        if (seq !== renderSeqRef.current) return;
        const parsed = parseUiRenderReply(raw);
        if (!parsed) return;
        const nextList = findFirstList(parsed.tree.children);
        if (nextList) {
          setAppendedItems((prev) => {
            const seen = new Set(prev.map((i) => i.id));
            return [...prev, ...nextList.items.filter((i) => !seen.has(i.id))];
          });
          setNextCursorOverride(nextList.next ?? null);
        }
      } catch (err) {
        api.toast(err instanceof Error ? err.message : String(err));
      } finally {
        setLoadingMore(false);
      }
    },
    [loadingMore, routeParams, queryOverride, api, screenId],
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
            <button type="button" className="hui-btn" onClick={() => void fetchScreen()}>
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
    onLoadMore: (cursor) => void handleLoadMore(cursor),
    loadingMore,
    appendedItems,
    nextCursorOverride,
    onFormSuccess: ({ closeSheet, refresh, toast, navigate }) => {
      if (closeSheet) setActiveSheet(null);
      if (toast) api.toast(toast);
      if (navigate) api.openScreen(navigate.screen, navigate.params);
      if (refresh) void fetchScreen();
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
            <ActionButton key={i} action={a} busy={actionBusy} onClick={() => handleAction(a)} />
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
          <RenderNode key={(child as { id?: string }).id ?? idx} node={child} ctx={ctx} />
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
            initialTopics={[]}
            api={api}
            paramsOverride={detailTarget.params}
            embedded
            onCloseEmbedded={() => setDetailTarget(null)}
          />
        </div>
      )}
      {activeSheet && (
        <SheetDialog sheet={activeSheet} ctx={ctx} onClose={() => setActiveSheet(null)} />
      )}
      {pendingConfirm && pendingConfirm.confirm && (
        <ConfirmDialog
          confirm={pendingConfirm.confirm}
          busy={actionBusy}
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

export function createDeclarativeScreenComponent(meta: UiScreenMeta) {
  return function DeclarativeScreen({ api }: { api: ShellApi }) {
    return <DeclarativeScreenView screenId={meta.id} initialTopics={meta.topics} api={api} />;
  };
}
