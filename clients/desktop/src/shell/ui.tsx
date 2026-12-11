// The small parts that each surface of the shell uses: the whose-move marks,
// the icon button, the menu, and the guard around the code of a product.

import { Component, forwardRef, useEffect, useRef, type ButtonHTMLAttributes, type ReactNode } from "react";
import { displayShortcut } from "../lib/shortcuts";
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

/** Closes a floating surface on a click outside it or on Escape. */
export function useDismiss<T extends HTMLElement>(open: boolean, close: () => void) {
  const ref = useRef<T>(null);
  const closeRef = useRef(close);
  closeRef.current = close;
  useEffect(() => {
    if (!open) return;
    const onDown = (e: MouseEvent) => {
      if (ref.current && !ref.current.contains(e.target as Node)) closeRef.current();
    };
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.stopPropagation();
      e.preventDefault();
      closeRef.current();
    };
    document.addEventListener("mousedown", onDown);
    window.addEventListener("keydown", onKey, true);
    return () => {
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

/** A floating list of choices. The current choice has the check. */
export function Menu({ label, items, value, onPick, place = "up", width, footer }: MenuProps) {
  return (
    <div className={`pop fresh ${place}`} role="menu" style={width ? { width } : undefined}>
      {label && <div className="pop-label">{label}</div>}
      {items.map((item) => (
        <button
          key={item.value}
          type="button"
          role="menuitemradio"
          aria-checked={item.value === value}
          className={`mi ${item.warm ? "warm" : ""}`}
          onClick={() => onPick(item.value)}
        >
          {value !== undefined && <span className="ck">{item.value === value && <Icon name="check" />}</span>}
          {item.detail ? (
            <span>
              <b>{item.label}</b>
              <small>{item.detail}</small>
            </span>
          ) : (
            <span className={item.mono ? "mono" : undefined}>{item.label}</span>
          )}
        </button>
      ))}
      {footer}
    </div>
  );
}

/**
 * Keeps a failure of product code inside its own place: the shell draws
 * `fallback` there and goes on.
 */
export class Guard extends Component<{ children: ReactNode; fallback?: ReactNode; onError?: () => void }, { failed: boolean }> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  componentDidCatch(error: unknown) {
    console.warn("A contribution failed:", error);
    this.props.onError?.();
  }

  render() {
    return this.state.failed ? this.props.fallback ?? null : this.props.children;
  }
}

export function copyText(text: string): Promise<void> {
  return navigator.clipboard?.writeText(text) ?? Promise.reject(new Error("The clipboard is not available"));
}
