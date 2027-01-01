// Maps canonical `Helyx.UI` semantic icon names to Desktop's published `IconName` ABI
// without altering `icons.tsx` or `priv/desktop_types/icons.d.ts`.

import type { UiIconName } from "../../../shared/ui";
import type { IconName } from "./icons";

export const DESKTOP_UI_ICONS: Record<UiIconName, IconName> = {
  file: "file",
  search: "search",
  plus: "plus",
  check: "check",
  pin: "pin",
  clock: "clock",
  eye: "eye",
  shield: "shield",
  gear: "gear",
  chat: "aside",
};

export function desktopUiIcon(name?: UiIconName): IconName | undefined {
  return name ? DESKTOP_UI_ICONS[name] : undefined;
}
