import { useCallback, useEffect, useMemo, useRef, useState, type KeyboardEvent, type ReactNode } from "react";
import { FAVORITES_TAB, effortNote, favoriteModels, formatContext, initialTab, pickerView, type ModelEntry, type ModelMemory, type PickerView, type ProviderEntry } from "../lib/models";
import { Icon } from "./icons";
import { ProviderIcon } from "./providerIcons";
import { isMac, keys } from "./ui";

interface ModelPickerProps {
  catalog: ModelEntry[];
  providers: ProviderEntry[];
  /** The favorites of the person. */
  memory: ModelMemory;
  current: ModelEntry | null;
  /** The thinking level of the current model. */
  effort: string | null;
  onPick: (model: ModelEntry) => void;
  onEffort: (level: string) => void;
  onPin: (ref: string) => void;
  onProviders: () => void;
  onClose: () => void;
  /** What a product puts on the right of the foot, through the regions. */
  foot?: ReactNode;
}

interface ModelListProps {
  view: PickerView;
  /** The earlier generations show. */
  open: boolean;
  onToggle: () => void;
  /** The first nine rows have the keys ⌘1 to ⌘9: the list is the favorites. */
  numbered: boolean;
  /** What the list says when it has no row. */
  empty: string;
  /** The ref of the current model. */
  current: string | null;
  /** The refs of the favorite models. */
  favorites: string[];
  /** The index of the row that the arrow keys are on. */
  active: number;
  onActive: (index: number) => void;
  onPick: (model: ModelEntry) => void;
  onPin: (ref: string) => void;
}

/**
 * The models of the middle pane. The current generation shows at once. The
 * earlier generations are behind `Show more`, and open in place. Each row
 * has a star that adds the model to Favorites or removes it.
 */
export function ModelList({ view, open, onToggle, numbered, empty, current, favorites, active, onActive, onPick, onPin }: ModelListProps) {
  const row = (m: ModelEntry, index: number) => {
    const favorite = favorites.includes(m.ref);
    const key = numbered && index < 9 ? index + 1 : 0;
    return (
      <div key={m.ref} className={`mr ${m.ref === current ? "cur" : ""} ${index === active ? "kb" : ""} ${m.legacy ? "old" : ""}`} role="option" aria-selected={m.ref === current} onMouseMove={() => onActive(index)}>
        <button type="button" className="mr-main" aria-disabled={m.limited} onClick={() => onPick(m)}>
          <ProviderIcon id={m.provider} />
          <span className="mn">{m.name}</span>
          {m.limited ? <span className="mq">Limit reached</span> : view.mixed && <span className="mq">{m.legacy ? "Earlier" : m.providerName}</span>}
        </button>
        <button type="button" className={`star ${favorite ? "on" : ""}`} aria-pressed={favorite} aria-label={`${favorite ? "Remove" : "Add"} ${m.name} ${favorite ? "from" : "to"} favorites`} title={favorite ? "Remove from favorites" : "Add to favorites"} onClick={() => onPin(m.ref)}>
          <Icon name={favorite ? "starFill" : "star"} small />
        </button>
        {key > 0 && <kbd>{keys(`⌘${key}`)}</kbd>}
      </div>
    );
  };
  return (
    <div className="mp-list scroll" role="listbox" aria-label="Models">
      {view.models.length === 0 && <p className="mp-none">{empty}</p>}
      {view.models.map(row)}
      {view.earlier.length > 0 && (
        <>
          <button type="button" className="mp-more" aria-expanded={open} onClick={onToggle}>
            <Icon name="chevD" small />
            <span>{open ? "Show less" : "Show more"}</span>
            <span className="sp" />
            <span className="num">{view.earlier.length} earlier</span>
          </button>
          {open && view.earlier.map((m, i) => row(m, view.models.length + i))}
        </>
      )}
    </div>
  );
}

/** The most that the popover is high, and the least. It gets shorter when the room above the composer is small. */
const MAX_HEIGHT = 348;
const MIN_HEIGHT = 250;

/** Makes the popover fit the room between the top of the window and the composer. */
function fitHeight(el: HTMLElement | null) {
  const host = el?.offsetParent;
  if (el && host) el.style.height = `${Math.max(MIN_HEIGHT, Math.min(MAX_HEIGHT, host.getBoundingClientRect().top - 54))}px`;
}

/**
 * The model popover: three panes and a foot. The rail has Favorites and one
 * tab for each provider. The middle pane has the search and the models: the
 * current generation first, the earlier ones behind `Show more`. The right
 * pane has the thinking levels of the current model. A click on a model or
 * on a level changes the Model chip at once, and the popover stays open.
 */
export function ModelPicker({ catalog, providers, memory, current, effort, onPick, onEffort, onPin, onProviders, onClose, foot }: ModelPickerProps) {
  const [query, setQuery] = useState("");
  const [tab, setTab] = useState(() => initialTab(current, memory, providers));
  const [more, setMore] = useState<Record<string, boolean>>({});
  const [active, setActive] = useState(0);
  const root = useRef<HTMLDivElement | null>(null);
  const input = useRef<HTMLInputElement>(null);

  const searching = query.trim() !== "";
  const view = useMemo(() => pickerView({ catalog, providers, memory, query, tab }), [catalog, providers, memory, query, tab]);
  const favorites = useMemo(() => favoriteModels(catalog, memory), [catalog, memory]);
  const open = !!more[tab];
  const rows = open ? [...view.models, ...view.earlier] : view.models;

  useEffect(() => input.current?.focus(), []);
  useEffect(() => setActive(0), [query, tab]);
  // The popover is above the composer. With little room there, it gets shorter, before the first paint.
  const setRoot = useCallback((el: HTMLDivElement | null) => {
    root.current = el;
    fitHeight(el);
  }, []);
  useEffect(() => {
    const fit = () => fitHeight(root.current);
    window.addEventListener("resize", fit);
    return () => window.removeEventListener("resize", fit);
  }, []);

  const pick = (model: ModelEntry | undefined) => {
    if (model && !model.limited) onPick(model);
  };
  const show = (next: string) => {
    setTab(next);
    setQuery("");
    input.current?.focus();
  };

  const onKeyDown = (e: KeyboardEvent) => {
    const mod = isMac ? e.metaKey : e.ctrlKey;
    if (mod && /^[1-9]$/.test(e.key)) {
      e.preventDefault();
      pick(favorites[Number(e.key) - 1]);
    } else if (e.key === "Enter" && e.target === input.current) {
      e.preventDefault();
      if (rows[active] && !rows[active].limited) {
        onPick(rows[active]);
        onClose();
      }
    } else if (e.key === "ArrowDown") {
      e.preventDefault();
      setActive((i) => Math.min(rows.length - 1, i + 1));
    } else if (e.key === "ArrowUp") {
      e.preventDefault();
      setActive((i) => Math.max(0, i - 1));
    }
  };

  const hint = favorites.length > 1 ? `${keys("⌘1")} to ${keys(`⌘${Math.min(9, favorites.length)}`)} pick a favorite` : favorites.length === 1 ? `${keys("⌘1")} picks the favorite` : "A star adds a model to Favorites";
  const levels = current?.efforts ?? [];
  const note = effortNote(effort);

  return (
    <div className="pop mp fresh" ref={setRoot} role="dialog" aria-label="Model and thinking level" onKeyDown={onKeyDown}>
      <div className="mp-rail" role="tablist" aria-orientation="vertical" aria-label="Providers">
        <button type="button" role="tab" className="rb" aria-selected={!searching && tab === FAVORITES_TAB} aria-label="Favorites" data-tip="Favorites" onClick={() => show(FAVORITES_TAB)}>
          <Icon name="starFill" />
        </button>
        <hr />
        {providers.map((p) => (
          <button key={p.id} type="button" role="tab" className="rb" aria-selected={!searching && tab === p.id} aria-label={p.name} data-tip={p.name} onClick={() => show(p.id)}>
            <ProviderIcon id={p.id} />
          </button>
        ))}
        <span className="sp" />
        <button type="button" className="rb" aria-label="Add a provider" data-tip="Add a provider" onClick={onProviders}>
          <Icon name="plus" />
        </button>
      </div>

      <div className="mp-mid">
        <label className="mp-find">
          <Icon name="search" small />
          <input ref={input} value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Search models..." autoComplete="off" spellCheck={false} aria-label="Search models" />
        </label>
        <div className="mp-head">{view.head}</div>
        <ModelList
          view={view}
          open={open}
          onToggle={() => setMore((m) => ({ ...m, [tab]: !open }))}
          numbered={!searching && tab === FAVORITES_TAB}
          empty={searching ? `No model matches “${query.trim()}”.` : tab === FAVORITES_TAB ? "No favorites yet. Open a provider and select the star of a model." : "This provider has no model."}
          current={current?.ref ?? null}
          favorites={memory.pinned}
          active={active}
          onActive={setActive}
          onPick={pick}
          onPin={onPin}
        />
      </div>

      <div className="mp-right">
        <div className="mp-rh">
          <span>Thinking level</span>
          {current && <b title={current.name}>{current.short}</b>}
        </div>
        {levels.length > 0 ? (
          <div role="menu" aria-label="Thinking level">
            {levels.map((level) => (
              <button key={level} type="button" role="menuitemradio" aria-checked={level === effort} className="lv" onClick={() => onEffort(level)}>
                {level}
                <Icon name="check" />
              </button>
            ))}
            {note && <p className="lv-d">{note}</p>}
          </div>
        ) : (
          <p className="lv-d">{current ? "This model has no thinking levels." : "Pick a model to see its thinking levels."}</p>
        )}
        {current?.context != null && <div className="mp-facts num">{formatContext(current.context)} context</div>}
      </div>

      <div className="mp-foot">
        <span className="mp-hint">{hint}</span>
        {foot}
      </div>
    </div>
  );
}
