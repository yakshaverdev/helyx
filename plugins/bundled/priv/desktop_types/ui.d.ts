// Public Desktop shell ABI for `@helyx/desktop-shell/shell/ui`.

import type { ButtonHTMLAttributes, Component, ForwardRefExoticComponent, JSX, ReactNode, RefAttributes, RefObject } from "react";
import type { IconName } from "./icons";

export declare const isMac: boolean;
export declare function keys(shortcut: string): string;
export declare function Dot(): JSX.Element;
export declare function Ring(): JSX.Element;

export interface IconButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  icon: IconName;
  label: string;
  shortcut?: string;
  pressed?: boolean;
  small?: boolean;
}

export declare const IconButton: ForwardRefExoticComponent<IconButtonProps & RefAttributes<HTMLButtonElement>>;

export declare function useDismiss<T extends HTMLElement>(open: boolean, close: () => void): RefObject<T | null>;

export interface MenuItem {
  value: string;
  label: ReactNode;
  detail?: string;
  warm?: boolean;
  mono?: boolean;
  icon?: ReactNode;
}

export interface MenuProps {
  label?: string;
  items: MenuItem[];
  value?: string | null;
  onPick: (value: string) => void;
  place?: "up" | "down" | "up right" | "down right";
  width?: number;
  footer?: ReactNode;
}

export declare function MenuItems(props: Pick<MenuProps, "items" | "value" | "onPick">): JSX.Element;
export declare function Menu(props: MenuProps): JSX.Element;

export interface GuardProps {
  children: ReactNode;
  name?: string;
  fallback?: ReactNode;
  silent?: boolean;
  onError?: () => void;
  onUndo?: () => void;
  onSafeMode?: () => void;
  onFix?: () => void;
}

export declare class Guard extends Component<GuardProps, { failed: boolean }> {
  state: { failed: boolean };
  static getDerivedStateFromError(): { failed: boolean };
  componentDidCatch(error: unknown): void;
  render(): ReactNode;
}

export declare function copyText(text: string): Promise<void>;
