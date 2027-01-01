// Maps canonical `Helyx.UI` semantic icon names to Mobile's `IconName`.

import type { UiIconName } from "../../../shared/ui";
import type { IconName } from "./Icon";

export const MOBILE_UI_ICONS: Record<UiIconName, IconName> = {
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
  close: "close",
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
  chat: "chat",
  copy: "copy",
  link: "link",
  archive: "archive",
  code: "code",
  run: "run",
  server: "server",
  monitor: "monitor",
  phone: "phone",
};

export function mobileUiIcon(name?: UiIconName): IconName | undefined {
  return name && Object.prototype.hasOwnProperty.call(MOBILE_UI_ICONS, name)
    ? MOBILE_UI_ICONS[name]
    : undefined;
}
