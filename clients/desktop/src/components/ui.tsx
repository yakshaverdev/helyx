import { forwardRef, useEffect, useRef, useState, type ButtonHTMLAttributes, type ReactNode } from "react";
import { Check, ChevronDown, Loader2, type LucideIcon } from "lucide-react";

export const isMac = typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent);

/** The shortcut key: ⌘ on macOS, Ctrl elsewhere. */
export function modKey(e: KeyboardEvent | React.KeyboardEvent): boolean {
  return isMac ? e.metaKey : e.ctrlKey;
}

export function Kbd({ children }: { children: ReactNode }) {
  return <kbd className="kbd">{children}</kbd>;
}

interface IconButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  icon: LucideIcon;
  label: string;
  shortcut?: string;
  active?: boolean;
  size?: number;
}

export const IconButton = forwardRef<HTMLButtonElement, IconButtonProps>(function IconButton(
  { icon: Icon, label, shortcut, active, size = 16, className = "", ...rest },
  ref,
) {
  return (
    <button
      ref={ref}
      type="button"
      className={`icon-btn ${active ? "is-active" : ""} ${className}`}
      aria-label={label}
      aria-pressed={active}
      title={shortcut ? `${label} (${shortcut})` : label}
      {...rest}
    >
      <Icon size={size} strokeWidth={1.75} aria-hidden />
    </button>
  );
});

export function Spinner({ size = 14 }: { size?: number }) {
  return <Loader2 className="spin" size={size} strokeWidth={2} aria-label="Working" />;
}

export type DotTone = "working" | "waiting" | "unread" | "idle" | "error" | "success";

export function StatusDot({ tone, label }: { tone: DotTone; label?: string }) {
  return <span className={`dot dot-${tone}`} role={label ? "img" : undefined} aria-label={label} />;
}

/** Closes on a click outside `ref` or on Escape. */
export function useDismiss(open: boolean, close: () => void) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    if (!open) return;
    const onDown = (e: MouseEvent) => {
      if (ref.current && !ref.current.contains(e.target as Node)) close();
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.stopPropagation();
        close();
      }
    };
    document.addEventListener("mousedown", onDown);
    window.addEventListener("keydown", onKey, true);
    return () => {
      document.removeEventListener("mousedown", onDown);
      window.removeEventListener("keydown", onKey, true);
    };
  }, [open, close]);
  return ref;
}

export interface SelectOption<T extends string> {
  value: T;
  label: string;
  detail?: string;
  group?: string;
  badge?: string;
}

interface SelectProps<T extends string> {
  value: T;
  options: SelectOption<T>[];
  onChange: (value: T) => void;
  icon?: LucideIcon;
  label: string;
  display?: string;
  disabled?: boolean;
  placement?: "up" | "down";
}

/** A pill that opens a popover list, grouped when options carry `group`. */
export function Select<T extends string>({ value, options, onChange, icon: Icon, label, display, disabled, placement = "up" }: SelectProps<T>) {
  const [open, setOpen] = useState(false);
  const ref = useDismiss(open, () => setOpen(false));
  const current = options.find((o) => o.value === value);
  let lastGroup: string | undefined;
  return (
    <div className="select" ref={ref}>
      <button
        type="button"
        className="pill pill-button"
        aria-haspopup="listbox"
        aria-expanded={open}
        aria-label={`${label}: ${current?.label ?? value}`}
        title={label}
        disabled={disabled}
        onClick={() => setOpen((o) => !o)}
      >
        {Icon && <Icon size={13} strokeWidth={1.75} aria-hidden />}
        <span className="pill-text">{display ?? current?.label ?? value}</span>
        <ChevronDown size={12} strokeWidth={2} aria-hidden className="pill-chevron" />
      </button>
      {open && (
        <div className={`popover popover-${placement}`} role="listbox" aria-label={label}>
          {options.map((o) => {
            const header = o.group && o.group !== lastGroup ? o.group : null;
            lastGroup = o.group;
            return (
              <div key={o.value}>
                {header && <div className="popover-group">{header}</div>}
                <button
                  type="button"
                  role="option"
                  aria-selected={o.value === value}
                  className={`popover-item ${o.value === value ? "is-selected" : ""}`}
                  onClick={() => {
                    onChange(o.value);
                    setOpen(false);
                  }}
                >
                  <span className="popover-check">{o.value === value && <Check size={13} strokeWidth={2} aria-hidden />}</span>
                  <span className="popover-label">
                    <span>{o.label}</span>
                    {o.detail && <span className="popover-detail">{o.detail}</span>}
                  </span>
                  {o.badge && <span className="badge">{o.badge}</span>}
                </button>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}

export function copyText(text: string): Promise<void> {
  return navigator.clipboard?.writeText(text) ?? Promise.reject(new Error("clipboard unavailable"));
}
