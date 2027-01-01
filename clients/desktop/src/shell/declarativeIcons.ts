// Maps canonical `Helyx.UI` semantic icon names to Desktop's published `IconName` ABI
// without altering `icons.tsx` or `priv/desktop_types/icons.d.ts`.

import type { UiIconName } from "../../../shared/ui";
import type { IconName } from "./icons";

export const DESKTOP_UI_ICONS: Record<UiIconName, IconName> = {
  file: "file",
  folder: "folder",
  list: "list",
  table: "table",
  chart: "chart",
  search: "search",
  filter: "filter",
  sort: "sort",
  plus: "plus",
  minus: "minus",
  close: "x",
  check: "check",
  pin: "pin",
  star: "star",
  bell: "bell",
  clock: "clock",
  eye: "eye",
  shield: "shield",
  key: "key",
  gear: "gear",
  sliders: "sliders",
  chat: "aside",
  copy: "copy",
  link: "link",
  archive: "archive",
  code: "code",
  run: "run",
  server: "server",
  monitor: "monitor",
  phone: "phone",
};

export function desktopUiIcon(name?: UiIconName): IconName | undefined {
  return name && Object.prototype.hasOwnProperty.call(DESKTOP_UI_ICONS, name)
    ? DESKTOP_UI_ICONS[name]
    : undefined;
}
