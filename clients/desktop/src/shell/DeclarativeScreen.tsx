// Thin Desktop renderer for declarative `Helyx.UI` v1 screens.
// Delegates all screen/form lifecycle, pagination, reload, sheet ownership, and
// idempotency to the shared `createDeclarativeScreenController` and
// `createDeclarativeFormController` in `clients/shared/ui/controller.ts`.

import { Component, memo, useEffect, useMemo, useRef, useState, useSyncExternalStore, type ComponentType, type ReactNode } from "react";
import type { ScreenParams } from "../../../shared/screenNav";
import {
  computeChartGeometry,
  computeProgressPercent,
  countSiblingIds,
  createDeclarativeFormController,
  createDeclarativeScreenController,
  filterListItems,
  formatChartTooltipValue,
  formatTableCell,
  listKeyOf,
  nodePathSegment,
  readTableCell,
  sheetContentPath,
  sortTableRows,
  stableParamsKey,
  tableRowOwnerPath,
  type DeclarativeFormController,
  type DeclarativeScreenController,
  type FormRefreshResult,
  type FormSuccessEvent,
  type ListPaginationState,
  type UiAction,
  type UiBadgeNode,
  type UiChartNode,
  type UiConfirm,
  type UiDisplayNode,
  type UiField,
  type UiFieldValue,
  type UiFormNode,
  type UiListItem,
  type UiListNode,
  type UiNode,
  type UiProgressNode,
  type UiSheetAction,
  type UiTableNode,
  type UiWidgetNode,
} from "../../../shared/ui";
import { resolveUiFallbackText } from "../../../shared/uiFallback";
import { desktopUiIcon } from "./declarativeIcons";
import { Icon } from "./icons";
import { Markdown } from "./Markdown";
import type { ShellApi } from "./regions";
import { copyText, useDismiss } from "./ui";

export interface DesktopWidgetProps {
  name: string;
  props: Record<string, unknown>;
  api: ShellApi;
}

export type DesktopWidgetComponent = ComponentType<DesktopWidgetProps>;
export type DesktopWidgetRegistry = Record<string, DesktopWidgetComponent>;

interface RenderContext {
  screenId: string;
  api: ShellApi;
  widgets?: DesktopWidgetRegistry;
  connected: boolean;
  busy: boolean;
  rendering: boolean;
  queryMismatch: boolean;
  onAction: (act: UiAction, ownerPath: string, actionIndex: number) => void;
  onSelectDetail: (detailScreen: string, selectionKey: string, item: Pick<UiListItem, "id" | "params">) => void;
  selectedDetailKey: string | null;
  onSearchServer: (paramName: string, query: string) => void;
  onLoadMore: (targetListKey: string, cursor: string) => void;
  loadingMoreKey: string | null;
  paginationByList: Record<string, ListPaginationState>;
  onFormSuccess: (opts: FormSuccessEvent) => Promise<FormRefreshResult>;
  onReloadForm: (formPath: string, formId: string) => Promise<FormRefreshResult>;
  onFeedback: (msg: string, expectedSheetInstance?: number) => void;
  onClearSheetNotice: (expectedSheetInstance?: number) => void;
  onCloseSheet?: (expectedInstance?: number) => boolean | void;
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
  const isToggle = field.type === "toggle";
  const strVal = value === null || value === undefined ? "" : String(value);

  return (
    <div className={`hui-field ${error ? "has-error" : ""} ${isToggle ? "is-toggle" : ""}`}>
      {!isToggle && (
        <label className="hui-label" htmlFor={inputId}>
          {field.label}
          {field.required && <span className="hui-req" aria-hidden="true">*</span>}
        </label>
      )}

      {field.type === "text" && (
        <input
          id={inputId}
          type="text"
          className="hui-input"
          value={strVal}
          placeholder={field.placeholder}
          disabled={disabled}
          aria-invalid={error ? "true" : undefined}
          onChange={(e) => onChange(e.target.value)}
        />
      )}

      {field.type === "textarea" && (
        <textarea
          id={inputId}
          className="hui-textarea"
          rows={4}
          value={strVal}
          placeholder={field.placeholder}
          disabled={disabled}
          aria-invalid={error ? "true" : undefined}
          onChange={(e) => onChange(e.target.value)}
        />
      )}

      {field.type === "number" && (
        <input
          id={inputId}
          type="number"
          className="hui-input"
          value={strVal}
          placeholder={field.placeholder}
          min={field.min}
          max={field.max}
          step={field.step}
          disabled={disabled}
          aria-invalid={error ? "true" : undefined}
          onChange={(e) => onChange(e.target.value)}
        />
      )}

      {field.type === "date" && (
        <input
          id={inputId}
          type="date"
          className="hui-input"
          value={strVal}
          disabled={disabled}
          aria-invalid={error ? "true" : undefined}
          onChange={(e) => onChange(e.target.value)}
        />
      )}

      {field.type === "select" && (
        <select
          id={inputId}
          className="hui-input"
          value={strVal}
          disabled={disabled}
          aria-invalid={error ? "true" : undefined}
          onChange={(e) => onChange(e.target.value)}
        >
          {!field.required && <option value="">Select…</option>}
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
            const active = strVal === opt.value;
            return (
              <button
                key={opt.value}
                type="button"
                role="radio"
                aria-checked={active}
                className={`hui-seg-btn ${active ? "active" : ""}`}
                disabled={disabled}
                onClick={() => onChange(opt.value)}
              >
                {opt.label}
              </button>
            );
          })}
        </div>
      )}

      {isToggle && (
        <label className="hui-toggle-row" htmlFor={inputId}>
          <input
            id={inputId}
            type="checkbox"
            checked={Boolean(value)}
            disabled={disabled}
            onChange={(e) => onChange(e.target.checked)}
          />
          <span className="hui-label">{field.label}</span>
        </label>
      )}

      {field.help && !error && <div className="hui-help">{field.help}</div>}
      {error && (
        <div className="hui-field-error" role="alert">
          {error}
        </div>
      )}
    </div>
  );
}

function DeclarativeForm({
  form,
  formPath,
  defaultScreenId,
  api,
  onSuccess,
  onReload,
  onFeedback,
  onClearSheetNotice,
  onCancel,
  inSheet = false,
  sheetInstance,
}: {
  form: UiFormNode;
  formPath: string;
  defaultScreenId: string;
  api: ShellApi;
  onSuccess: RenderContext["onFormSuccess"];
  onReload: RenderContext["onReloadForm"];
  onFeedback: RenderContext["onFeedback"];
  onClearSheetNotice: RenderContext["onClearSheetNotice"];
  onCancel?: RenderContext["onCloseSheet"];
  inSheet?: boolean;
  sheetInstance?: number;
}) {
  const latestDeps = useRef({ api, onSuccess, onReload, onFeedback, onClearSheetNotice, onCancel, defaultScreenId, formPath, inSheet, sheetInstance });
  latestDeps.current = { api, onSuccess, onReload, onFeedback, onClearSheetNotice, onCancel, defaultScreenId, formPath, inSheet, sheetInstance };

  const ctrlRef = useRef<DeclarativeFormController | null>(null);
  if (!ctrlRef.current) {
    ctrlRef.current = createDeclarativeFormController({
      initialForm: form,
      formPath,
      defaultScreenId,
      inSheet,
      sheetInstance,
      invoke: (op, params, opts) => latestDeps.current.api.bridge.invoke(op, params, opts),
      isConnected: () => latestDeps.current.api.state.server.kind === "connected",
      onSuccess: (ev) => latestDeps.current.onSuccess(ev),
      onRefresh: () =>
        latestDeps.current.onReload(latestDeps.current.formPath, ctrlRef.current!.getSnapshot().form.id),
      onCloseSheet: (inst) => latestDeps.current.onCancel?.(inst),
      onClearSheetNotice: (inst) => latestDeps.current.onClearSheetNotice(inst),
      onToast: (msg, inst) => latestDeps.current.onFeedback(msg, inst),
    });
  }
  const ctrl = ctrlRef.current;
  const state = useSyncExternalStore(ctrl.subscribe, ctrl.getSnapshot);

  useEffect(() => {
    ctrl.syncForm(form);
  }, [ctrl, form]);

  const active = state.form;
  return (
    <form
      className="hui-form"
      onSubmit={(e) => {
        e.preventDefault();
        void ctrl.submit();
      }}
      noValidate
    >
      {active.title && <h3 className="hui-form-title">{active.title}</h3>}
      {state.banner && (
        <div className={`hui-callout tone-${state.banner.kind === "conflict" ? "warning" : "danger"}`} role="alert">
          <div className="hui-callout-body">{state.banner.message}</div>
          {(state.banner.kind === "conflict" || state.refreshBlocked) && (
            <div className="hui-actions">
              <button
                type="button"
                className="hui-btn sm"
                disabled={state.submitting}
                onClick={() => void ctrl.reloadLatest()}
              >
                Reload latest
              </button>
            </div>
          )}
        </div>
      )}
      {active.fields.map((field) => (
        <FormFieldRow
          key={field.name}
          formId={active.id}
          field={field}
          value={state.draft[field.name]}
          error={state.errors[field.name]}
          disabled={state.submitting || state.refreshBlocked}
          onChange={(v) => ctrl.setField(field.name, v)}
        />
      ))}
      <div className="hui-form-actions">
        {onCancel && (
          <button type="button" className="hui-btn" disabled={state.submitting} onClick={() => onCancel(sheetInstance)}>
            {active.cancel_label ?? "Cancel"}
          </button>
        )}
        <button
          type="submit"
          className={`hui-btn ${active.tone === "danger" ? "hui-btn-danger" : "hui-btn-accent"}`}
          disabled={state.submitting || state.refreshBlocked}
        >
          {state.submitting ? "Saving…" : (active.submit_label ?? "Save")}
        </button>
      </div>
    </form>
  );
}

function ListBlock({
  node,
  nodePath,
  ctx,
}: {
  node: UiListNode;
  nodePath: string;
  ctx: RenderContext;
}) {
  const key = listKeyOf(node, nodePath);
  const [localQuery, setLocalQuery] = useState(node.search_query ?? "");
  const userEditedRef = useRef(false);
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
            const itemSelectionKey = `${key}/item:${encodeURIComponent(item.id)}`;
            const selected = clickable && ctx.selectedDetailKey === itemSelectionKey;
            const icon = desktopUiIcon(item.icon);
            return (
              <li key={item.id} className={`hui-row ${selected ? "selected" : ""}`}>
                {clickable ? (
                  <button
                    type="button"
                    className="hui-row-main"
                    aria-current={selected ? "true" : undefined}
                    onClick={() => ctx.onSelectDetail(node.detail_screen!, itemSelectionKey, item)}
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

function TableBlock({
  node,
  nodePath,
  ctx,
}: {
  node: UiTableNode;
  nodePath: string;
  ctx?: RenderContext;
}) {
  const [sort, setSort] = useState<{ key: string; dir: "asc" | "desc" } | null>(null);
  const activeSort =
    sort && node.columns.some((c) => c.key === sort.key && c.sortable) ? sort : null;

  const displayRows = useMemo(
    () => (activeSort ? sortTableRows(node.rows, activeSort.key, activeSort.dir) : node.rows),
    [node.rows, activeSort],
  );

  const toggleSort = (colKey: string) => {
    setSort((prev) => {
      if (!prev || prev.key !== colKey) return { key: colKey, dir: "asc" };
      if (prev.dir === "asc") return { key: colKey, dir: "desc" };
      return null;
    });
  };

  const hasRowActions = Boolean(ctx && node.rows.some((r) => r.actions && r.actions.length > 0));
  const detailScreen = ctx ? node.detail_screen : undefined;

  return (
    <div className="hui-table-wrap">
      {(node.title || (ctx && node.actions && node.actions.length > 0)) && (
        <div className="hui-table-head">
          {node.title && <div className="hui-table-title">{node.title}</div>}
          {ctx && node.actions && node.actions.length > 0 && (
            <div className="hui-actions">
              {node.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={ctx.busy} compact onClick={() => ctx.onAction(a, nodePath, i)} />
              ))}
            </div>
          )}
        </div>
      )}

      {displayRows.length === 0 ? (
        <div className="hui-empty">
          <div className="hui-empty-title">{node.empty_title ?? "No rows"}</div>
          {node.empty_body && <div className="hui-empty-body">{node.empty_body}</div>}
        </div>
      ) : (
        <div className="hui-table-scroll">
          <table className="hui-table">
            <thead>
              <tr>
                {node.columns.map((col) => {
                  const isSorted = activeSort?.key === col.key;
                  const ariaSort = col.sortable
                    ? isSorted
                      ? activeSort.dir === "asc"
                        ? "ascending"
                        : "descending"
                      : "none"
                    : undefined;
                  return (
                    <th key={col.key} className={col.align === "right" ? "right" : undefined} aria-sort={ariaSort}>
                      {col.sortable ? (
                        <button
                          type="button"
                          className="hui-table-sort"
                          onClick={() => toggleSort(col.key)}
                        >
                          <span>{col.label}</span>
                          <Icon name={isSorted ? (activeSort.dir === "asc" ? "up" : "chevD") : "sort"} small />
                        </button>
                      ) : (
                        col.label
                      )}
                    </th>
                  );
                })}
                {hasRowActions && <th className="right" aria-label="Actions" />}
              </tr>
            </thead>
            <tbody>
              {displayRows.map((row) => {
                const clickable = Boolean(ctx && detailScreen);
                const rowSelectionKey = tableRowOwnerPath(nodePath, row.id);
                const selected = Boolean(clickable && ctx?.selectedDetailKey === rowSelectionKey);
                const openDetail = () => {
                  if (ctx && detailScreen) {
                    ctx.onSelectDetail(detailScreen, rowSelectionKey, { id: row.id, params: row.params });
                  }
                };
                return (
                  <tr
                    key={row.id}
                    className={
                      [
                        clickable ? "hui-table-row-clickable" : "",
                        selected ? "hui-table-row-selected" : "",
                        row.tone ? `tone-${row.tone}` : "",
                      ]
                        .filter(Boolean)
                        .join(" ") || undefined
                    }
                    tabIndex={clickable ? 0 : undefined}
                    onClick={clickable ? openDetail : undefined}
                    onKeyDown={
                      clickable
                        ? (e) => {
                            if (e.target === e.currentTarget && (e.key === "Enter" || e.key === " ")) {
                              e.preventDefault();
                              openDetail();
                            }
                          }
                        : undefined
                    }
                  >
                    {node.columns.map((col) => (
                      <td
                        key={col.key}
                        className={`${col.align === "right" ? "right" : ""} ${col.mono ? "mono" : ""}`.trim() || undefined}
                      >
                        {formatTableCell(readTableCell(row, col.key))}
                      </td>
                    ))}
                    {hasRowActions && ctx && (
                      <td className="right" onClick={(e) => e.stopPropagation()}>
                        <div className="hui-table-actions">
                          {row.actions?.map((a, i) => (
                            <ActionButton
                              key={i}
                              action={a}
                              busy={ctx.busy}
                              compact
                              onClick={() => ctx.onAction(a, tableRowOwnerPath(nodePath, row.id), i)}
                            />
                          ))}
                        </div>
                      </td>
                    )}
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}

function ChartBlock({ node }: { node: UiChartNode }) {
  const geom = useMemo(
    () => computeChartGeometry(node.kind, node.points, 400, node.height ?? 200),
    [node.kind, node.points, node.height],
  );
  const midY = (geom.plotTop + geom.plotBottom) / 2;

  return (
    <div className="hui-chart">
      {(node.title || node.subtitle || node.unit) && (
        <div className="hui-chart-head">
          <div className="hui-chart-head-row">
            {node.title && <div className="hui-chart-title">{node.title}</div>}
            {node.unit && <span className="hui-chart-unit">{node.unit}</span>}
          </div>
          {node.subtitle && <div className="hui-chart-subtitle">{node.subtitle}</div>}
        </div>
      )}
      <svg
        className="hui-chart-svg"
        viewBox={`0 0 ${geom.width} ${geom.height}`}
        style={{ height: geom.height, maxWidth: Math.round(geom.width * 1.4) }}
        role="img"
        aria-label={node.title ?? `${node.kind} chart`}
      >
        <line className="hui-chart-grid" x1={geom.plotLeft} x2={geom.plotRight} y1={geom.plotTop} y2={geom.plotTop} />
        <line className="hui-chart-grid" x1={geom.plotLeft} x2={geom.plotRight} y1={midY} y2={midY} strokeDasharray="3 3" />
        <line className="hui-chart-grid" x1={geom.plotLeft} x2={geom.plotRight} y1={geom.baselineY} y2={geom.baselineY} />

        <text className="hui-chart-axis" x={geom.plotLeft - 6} y={geom.plotTop + 4} textAnchor="end">
          {geom.maxLabel}
        </text>
        <text className="hui-chart-axis" x={geom.plotLeft - 6} y={midY + 4} textAnchor="end">
          {geom.midLabel}
        </text>
        <text className="hui-chart-axis" x={geom.plotLeft - 6} y={geom.plotBottom + 3} textAnchor="end">
          {geom.minLabel}
        </text>

        {node.kind === "bar" ? (
          geom.items.map((it, idx) => (
            <rect
              key={idx}
              className={`hui-chart-bar ${it.tone ? `tone-${it.tone}` : ""}`}
              x={it.x}
              y={it.y}
              width={it.width}
              height={it.height}
              rx={it.height > 0 ? 3 : 0}
            >
              <title>{`${it.label}: ${formatChartTooltipValue(it.value, node.unit)}`}</title>
            </rect>
          ))
        ) : (
          <>
            {geom.items.length > 1 && <polyline className="hui-chart-line" points={geom.polylinePoints} />}
            {geom.items.map((it, idx) => (
              <circle key={idx} className="hui-chart-dot" cx={it.cx} cy={it.cy} r={3.5}>
                <title>{`${it.label}: ${formatChartTooltipValue(it.value, node.unit)}`}</title>
              </circle>
            ))}
          </>
        )}

        {geom.items.map(
          (it, idx) =>
            it.showLabel && (
              <text
                key={`lbl-${idx}`}
                className="hui-chart-axis"
                x={it.cx}
                y={geom.height - 8}
                textAnchor={
                  node.kind === "line" && geom.items.length > 1
                    ? idx === 0
                      ? "start"
                      : idx === geom.items.length - 1
                        ? "end"
                        : "middle"
                    : "middle"
                }
              >
                {it.axisLabel}
              </text>
            ),
        )}
      </svg>
    </div>
  );
}

function BadgeBlock({ node }: { node: UiBadgeNode }) {
  const icon = desktopUiIcon(node.icon);
  return (
    <span className={`hui-badge tone-${node.tone ?? "neutral"}`}>
      {icon && <Icon name={icon} small />}
      <span>{node.label}</span>
    </span>
  );
}

function ProgressBlock({ node }: { node: UiProgressNode }) {
  const max = node.max ?? 100;
  const pct = computeProgressPercent(node.value, max);
  const detail = node.detail ?? `${Math.round(pct)}%`;
  return (
    <div className="hui-progress">
      {(node.label || detail) && (
        <div className="hui-progress-head">
          <span className="hui-progress-label">{node.label ?? ""}</span>
          <span className="hui-progress-detail">{detail}</span>
        </div>
      )}
      <div
        className="hui-progress-track"
        role="progressbar"
        aria-label={node.label ?? "Progress"}
        aria-valuenow={Math.min(node.value, max)}
        aria-valuemin={0}
        aria-valuemax={max}
      >
        <div
          className={`hui-progress-fill tone-${node.tone ?? "info"}`}
          style={{ width: `${pct}%` }}
        />
      </div>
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
  ctx?: RenderContext;
}) {
  switch (node.type) {
    case "section": {
      const sec = node as Extract<UiNode, { type: "section" }>;
      const counts = countSiblingIds(sec.children);
      return (
        <section className="hui-section">
          <div className="hui-section-head">
            <div>
              <h2 className="hui-section-title">{sec.title}</h2>
              {sec.subtitle && <p className="hui-subtitle">{sec.subtitle}</p>}
            </div>
            {ctx && sec.actions && sec.actions.length > 0 && (
              <div className="hui-actions">
                {sec.actions.map((a, i) => (
                  <ActionButton key={i} action={a} busy={ctx.busy} onClick={() => ctx.onAction(a, nodePath, i)} />
                ))}
              </div>
            )}
          </div>
          <div className="hui-stack">
            {sec.children.map((child, i) => {
              const seg = nodePathSegment(child, i, counts);
              return <RenderNode key={seg} node={child} nodePath={`${nodePath}/${seg}`} ctx={ctx} />;
            })}
          </div>
        </section>
      );
    }

    case "list":
      return ctx ? <ListBlock node={node as UiListNode} nodePath={nodePath} ctx={ctx} /> : null;

    case "table":
      return <TableBlock node={node as UiTableNode} nodePath={nodePath} ctx={ctx} />;

    case "form":
      return ctx ? (
        <DeclarativeForm
          form={node as UiFormNode}
          formPath={nodePath}
          defaultScreenId={ctx.screenId}
          api={ctx.api}
          onSuccess={ctx.onFormSuccess}
          onReload={ctx.onReloadForm}
          onFeedback={ctx.onFeedback}
          onClearSheetNotice={ctx.onClearSheetNotice}
          onCancel={ctx.onCloseSheet}
          inSheet={Boolean(ctx.onCloseSheet)}
          sheetInstance={ctx.sheetInstance}
        />
      ) : null;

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

    case "chart":
      return <ChartBlock node={node as UiChartNode} />;

    case "badge":
      return <BadgeBlock node={node as UiBadgeNode} />;

    case "progress":
      return <ProgressBlock node={node as UiProgressNode} />;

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
          {ctx && callout.actions && callout.actions.length > 0 && (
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
          {ctx && empty.actions && empty.actions.length > 0 && (
            <div className="hui-actions">
              {empty.actions.map((a, i) => (
                <ActionButton key={i} action={a} busy={ctx.busy} onClick={() => ctx.onAction(a, nodePath, i)} />
              ))}
            </div>
          )}
        </div>
      );
    }

    case "widget": {
      const widget = node as UiWidgetNode;
      const Custom =
        ctx?.widgets && Object.prototype.hasOwnProperty.call(ctx.widgets, widget.name)
          ? ctx.widgets[widget.name]
          : undefined;
      if (Custom && ctx) {
        const resetKey = `${widget.name}:${JSON.stringify(widget.props ?? {})}`;
        return (
          <WidgetGuard
            resetKey={resetKey}
            fallback={
              widget.fallback ? (
                <RenderNode node={widget.fallback} nodePath={`${nodePath}/fallback`} ctx={ctx} />
              ) : (
                <div className="hui-fallback">{`Widget failed: ${widget.name}`}</div>
              )
            }
          >
            <Custom name={widget.name} props={widget.props ?? {}} api={ctx.api} />
          </WidgetGuard>
        );
      }
      if (widget.fallback) {
        return <RenderNode node={widget.fallback} nodePath={`${nodePath}/fallback`} ctx={ctx} />;
      }
      return <div className="hui-fallback">{resolveUiFallbackText(node)}</div>;
    }

    default:
      return <div className="hui-fallback">{resolveUiFallbackText(node)}</div>;
  }
}

class WidgetGuard extends Component<
  { resetKey: string; fallback: ReactNode; children: ReactNode },
  { crashed: boolean; lastResetKey: string }
> {
  state = { crashed: false, lastResetKey: this.props.resetKey };
  static getDerivedStateFromError() {
    return { crashed: true };
  }
  static getDerivedStateFromProps(
    props: { resetKey: string },
    state: { crashed: boolean; lastResetKey: string },
  ) {
    if (props.resetKey !== state.lastResetKey) {
      return { crashed: false, lastResetKey: props.resetKey };
    }
    return null;
  }
  render() {
    return this.state.crashed ? this.props.fallback : this.props.children;
  }
}

class ChatBlockGuard extends Component<{ fallbackText: string; children: ReactNode }, { crashed: boolean }> {
  state = { crashed: false };
  static getDerivedStateFromError() {
    return { crashed: true };
  }
  render() {
    if (this.state.crashed) {
      return (
        <div className="prose">
          <p>{this.props.fallbackText}</p>
        </div>
      );
    }
    return this.props.children;
  }
}

/** Display-only renderer for `Helyx.UI` blocks embedded inside chat `UIBlock`s. */
export const DeclarativeBlockView = memo(function DeclarativeBlockView({
  block,
  fallbackText,
}: {
  block: UiDisplayNode;
  fallbackText?: string;
}) {
  return (
    <ChatBlockGuard fallbackText={fallbackText ?? resolveUiFallbackText(block)}>
      <div className="hui-chat-block">
        <RenderNode node={block} nodePath="chat" />
      </div>
    </ChatBlockGuard>
  );
});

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
  ctx: RenderContext;
  onClose: (expectedInstance?: number) => boolean | void;
}) {
  const ref = useDismiss<HTMLDivElement>(dismissEnabled, () => onClose(sheetInstance));
  return (
    <div className="hui-modal-backdrop" role="presentation">
      <div ref={ref} className="hui-modal" role="dialog" aria-modal="true" aria-label={sheet.title ?? sheet.label}>
        <div className="hui-modal-head">
          <h3>{sheet.title ?? sheet.label}</h3>
          <button type="button" className="ib sm" aria-label="Close" onClick={() => onClose(sheetInstance)}>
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
  widgets,
  paramsOverride,
  embedded = false,
  onCloseEmbedded,
}: {
  screenId: string;
  initialTopics: readonly string[];
  getScreenTopics?: (id: string) => readonly string[];
  api: ShellApi;
  widgets?: DesktopWidgetRegistry;
  paramsOverride?: ScreenParams;
  embedded?: boolean;
  onCloseEmbedded?: () => void;
}) {
  const routeParams = embedded ? paramsOverride : api.route?.params;
  const routeParamsKey = stableParamsKey(routeParams);
  const connected = api.state.server.kind === "connected";

  const [detailTarget, setDetailTarget] = useState<{ screen: string; selectionKey: string; params: ScreenParams } | null>(
    null,
  );

  const depsRef = useRef({ api, initialTopics, getScreenTopics, screenId });
  depsRef.current = { api, initialTopics, getScreenTopics, screenId };

  const ctrl = useMemo<DeclarativeScreenController>(
    () =>
      createDeclarativeScreenController({
        screenId,
        invoke: (op, params, opts) => depsRef.current.api.bridge.invoke(op, params, opts),
        subscribeChanges: (topics, fn) => depsRef.current.api.subscribeChanges(topics, fn),
        getInitialTopics: () =>
          depsRef.current.getScreenTopics
            ? depsRef.current.getScreenTopics(depsRef.current.screenId)
            : depsRef.current.initialTopics,
        isConnected: () => depsRef.current.api.state.server.kind === "connected",
        onOpenScreen: (s, p) => depsRef.current.api.openScreen(s, p),
        onOpenChat: (opts) => depsRef.current.api.openChat(opts),
        onToast: (msg) => depsRef.current.api.toast(msg),
        onCopy: (text, toast) => {
          void copyText(text).then(
            () => depsRef.current.api.toast(toast ?? "Copied"),
            () => depsRef.current.api.toast("Could not copy to clipboard."),
          );
        },
        onOpenUrl: (url) => {
          const opener = depsRef.current.api.bridge.openExternalUrl;
          if (opener) {
            void opener(url).catch((err) => {
              depsRef.current.api.toast(err instanceof Error ? err.message : "Could not open URL.");
            });
          } else {
            window.open(url, "_blank", "noopener,noreferrer");
          }
        },
      }),
    [screenId],
  );

  const state = useSyncExternalStore(ctrl.subscribe, ctrl.getSnapshot);

  useEffect(() => {
    ctrl.start(routeParams);
    return () => ctrl.stop();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ctrl]);

  useEffect(() => {
    ctrl.setRouteParams(routeParams);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ctrl, routeParamsKey]);

  if (state.loading && !state.reply) {
    return <div className="hui-loading">Loading…</div>;
  }

  if (state.error && !state.reply) {
    return (
      <div className="hui-screen">
        <div className="hui-callout tone-danger" role="alert">
          <div className="hui-callout-title">Could not load screen</div>
          <div className="hui-callout-body">{state.error}</div>
          <div className="hui-actions">
            <button type="button" className="hui-btn" onClick={() => void ctrl.refresh()}>
              Retry
            </button>
          </div>
        </div>
      </div>
    );
  }

  if (!state.reply) return null;

  const { tree } = state.reply;
  const rootCounts = countSiblingIds(tree.children);
  const ctx: RenderContext = {
    screenId,
    api,
    widgets,
    connected,
    busy: state.actionBusy,
    rendering: state.rendering,
    queryMismatch: state.queryMismatch,
    onAction: (act, ownerPath, idx) => ctrl.triggerAction(act, ownerPath, idx),
    onSelectDetail: (detailScreen, selectionKey, item) => {
      const params: ScreenParams = item.params ?? { id: item.id };
      if (embedded) {
        api.openScreen(detailScreen, params);
      } else {
        setDetailTarget({ screen: detailScreen, selectionKey, params });
      }
    },
    selectedDetailKey: detailTarget?.selectionKey ?? null,
    onSearchServer: (paramName, query) => ctrl.setSearchQuery(paramName, query),
    onLoadMore: (listKey, cursor) => void ctrl.loadMore(listKey, cursor),
    loadingMoreKey: state.loadingMoreKey,
    paginationByList: state.paginationByList,
    onFormSuccess: (ev) => ctrl.handleFormSuccess(ev),
    onReloadForm: (formPath, formId) => ctrl.reloadFormAt(formPath, formId),
    onFeedback: (msg, inst) => ctrl.showFeedback(msg, inst),
    onClearSheetNotice: (inst) => ctrl.clearSheetNotice(inst),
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
            <ActionButton
              key={i}
              action={a}
              busy={state.actionBusy}
              onClick={() => ctrl.triggerAction(a, "root", i)}
            />
          ))}
          {embedded && onCloseEmbedded && (
            <button type="button" className="ib sm" aria-label="Close detail" onClick={onCloseEmbedded}>
              <Icon name="x" small />
            </button>
          )}
        </div>
      </header>
      {state.error && (
        <div className="hui-callout tone-warning" role="alert">
          <div className="hui-callout-body">{state.error}</div>
        </div>
      )}
      <div className="hui-stack">
        {tree.children.map((child, idx) => {
          const seg = nodePathSegment(child, idx, rootCounts);
          return <RenderNode key={seg} node={child} nodePath={`root/${seg}`} ctx={ctx} />;
        })}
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
            widgets={widgets}
            paramsOverride={detailTarget.params}
            embedded
            onCloseEmbedded={() => setDetailTarget(null)}
          />
        </div>
      )}
      {state.activeSheet && (
        <SheetDialog
          key={state.activeSheet.instance}
          sheet={state.activeSheet.sheet}
          sheetKey={state.activeSheet.key}
          sheetInstance={state.activeSheet.instance}
          dismissEnabled={connected && state.pendingConfirm === null}
          ctx={ctx}
          onClose={(inst) => ctrl.closeSheet(inst)}
        />
      )}
      {state.pendingConfirm && state.pendingConfirm.confirm && (
        <ConfirmDialog
          confirm={state.pendingConfirm.confirm}
          busy={state.actionBusy}
          dismissEnabled={connected}
          onCancel={() => ctrl.cancelPendingConfirm()}
          onConfirm={() => ctrl.confirmPendingAction()}
        />
      )}
    </div>
  );
}
