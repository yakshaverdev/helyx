// The small parts that each surface of the shell uses: the whose-move marks,
// the icon button, the menu, and the guard around the code of a product.

import { Component, forwardRef, useEffect, useRef, type ButtonHTMLAttributes, type ReactNode } from "react";
import { displayShortcut } from "../lib/shortcuts";
import { FailedPartCard } from "./FailedPartCard";
import { Icon, type IconName } from "./icons";

export const isMac = typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent);

/** The text of a shortcut for this system. */
export const keys = (shortcut: string) => displayShortcut(shortcut, isMac);

/** Your move: a solid dot. */
export function Dot() {
  return <span className="dot-you" />;
}

/** The agent's move: an open ring that turns. */
export function Ring() {
  return <span className="ring" />;
}

interface IconButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  icon: IconName;
  label: string;
  shortcut?: string;
  pressed?: boolean;
  small?: boolean;
}

export const IconButton = forwardRef<HTMLButtonElement, IconButtonProps>(function IconButton(
  { icon, label, shortcut, pressed, small, className = "", ...rest },
  ref,
) {
  return (
    <button
      ref={ref}
      type="button"
      className={`ib ${small ? "sm" : ""} ${className}`}
      aria-label={label}
      aria-pressed={pressed}
      title={shortcut ? `${label}  ${keys(shortcut)}` : label}
      {...rest}
    >
      <Icon name={icon} />
    </button>
  );
});

/** The open floating surfaces, oldest first. Escape closes only the newest one. */
let layers: object[] = [];

/** Closes a floating surface on a click outside it or on Escape. */
export function useDismiss<T extends HTMLElement>(open: boolean, close: () => void) {
  const ref = useRef<T>(null);
  const closeRef = useRef(close);
  closeRef.current = close;
  useEffect(() => {
    if (!open) return;
    const layer = {};
    layers = [...layers, layer];
    const onDown = (e: MouseEvent) => {
      if (ref.current && !ref.current.contains(e.target as Node)) closeRef.current();
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== "Escape" || layers[layers.length - 1] !== layer) return;
      e.stopImmediatePropagation();
      e.preventDefault();
      closeRef.current();
    };
    document.addEventListener("mousedown", onDown);
    window.addEventListener("keydown", onKey, true);
    return () => {
      layers = layers.filter((l) => l !== layer);
      document.removeEventListener("mousedown", onDown);
      window.removeEventListener("keydown", onKey, true);
    };
  }, [open]);
  return ref;
}

export interface MenuItem {
  value: string;
  label: ReactNode;
  detail?: string;
  /** The label shows in the your-move ink: this choice puts the risk on the person. */
  warm?: boolean;
  mono?: boolean;
  /** A mark before the label, as the live dot of a server. */
  icon?: ReactNode;
}

interface MenuProps {
  label?: string;
  items: MenuItem[];
  value?: string | null;
  onPick: (value: string) => void;
  /** Where the menu opens from its anchor. */
  place?: "up" | "down" | "up right" | "down right";
  width?: number;
  footer?: ReactNode;
}

/** The rows of a menu. The current choice has the check. */
export function MenuItems({ items, value, onPick }: Pick<MenuProps, "items" | "value" | "onPick">) {
  return (
    <>
      {items.map((item) => (
        <button
          key={item.value}
          type="button"
          role="menuitemradio"
          aria-checked={item.value === value}
          className={`mi ${item.warm ? "warm" : ""}`}
          onClick={() => onPick(item.value)}
        >
          {item.icon}
          {item.detail ? (
            <span className="lbl">
              <b>{item.label}</b>
              <small>{item.detail}</small>
            </span>
          ) : (
            <span className={`lbl ${item.mono ? "mono" : ""}`}>{item.label}</span>
          )}
          {value !== undefined && <span className="ck">{item.value === value && <Icon name="check" />}</span>}
        </button>
      ))}
    </>
  );
}

/** A floating list of choices. */
export function Menu({ label, items, value, onPick, place = "up", width, footer }: MenuProps) {
  return (
    <div className={`pop fresh ${place}`} role="menu" style={width ? { width } : undefined}>
      {label && <div className="pop-label">{label}</div>}
      <MenuItems items={items} value={value} onPick={onPick} />
      {footer}
    </div>
  );
}

/**
 * Keeps a failure of product code inside its own place: the shell draws
 * `fallback` (or a calm `FailedPartCard` by default so broken UI never
 * silently vanishes) and goes on. Pass `silent` for invisible hooks/probes.
 */
export class Guard extends Component<
  {
    children: ReactNode;
    name?: string;
    fallback?: ReactNode;
    silent?: boolean;
    onError?: () => void;
    onUndo?: () => void;
    onSafeMode?: () => void;
    onFix?: () => void;
  },
  { failed: boolean }
> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  componentDidCatch(error: unknown) {
    console.warn("A contribution failed:", error);
    this.props.onError?.();
  }

  private retry = () => this.setState({ failed: false });

  render(): ReactNode {
    if (!this.state.failed) return this.props.children;
    if (this.props.silent) return null;
    if (this.props.fallback !== undefined) return this.props.fallback;
    return (
      <FailedPartCard
        name={this.props.name}
        onRetry={this.retry}
        onUndo={this.props.onUndo}
        onSafeMode={this.props.onSafeMode}
        onFix={this.props.onFix}
      />
    );
  }
}

export function copyText(text: string): Promise<void> {
  return navigator.clipboard?.writeText(text) ?? Promise.reject(new Error("The clipboard is not available"));
}
