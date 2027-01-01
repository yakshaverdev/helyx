// Maps canonical `Helyx.UI` semantic icon names to Mobile's `IconName`.

import type { UiIconName } from "../../../shared/ui";
import type { IconName } from "./Icon";

export const MOBILE_UI_ICONS: Record<UiIconName, IconName> = {
  file: "file",
  search: "search",
  plus: "plus",
  check: "check",
  pin: "pin",
  clock: "clock",
  eye: "eye",
  shield: "shield",
  gear: "gear",
  chat: "chat",
};

export function mobileUiIcon(name?: UiIconName): IconName | undefined {
  return name ? MOBILE_UI_ICONS[name] : undefined;
}
