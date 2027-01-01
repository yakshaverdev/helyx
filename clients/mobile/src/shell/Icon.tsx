// The line icons of the shell: 16 units, a 1.5 stroke, round ends. A filled
// form is only for a mark that is on (a pinned pin).

import Svg, { Circle, Path, Rect } from "react-native-svg";
import { useTheme } from "../theme/ThemeProvider";

export type IconName =
  | "back"
  | "chevronDown"
  | "chevronRight"
  | "plus"
  | "gear"
  | "search"
  | "arrowUp"
  | "stop"
  | "pin"
  | "clock"
  | "check"
  | "close"
  | "more"
  | "eye"
  | "eyeOff"
  | "shield"
  | "camera"
  | "paste"
  | "file"
  | "chat"
  | "folder"
  | "list"
  | "table"
  | "chart"
  | "filter"
  | "sort"
  | "star"
  | "bell"
  | "key"
  | "sliders"
  | "copy"
  | "link"
  | "archive"
  | "code"
  | "minus"
  | "run"
  | "server"
  | "monitor"
  | "phone";

const PATHS: { [K in IconName]: string } = {
  back: "M10 3.5 5.5 8l4.5 4.5",
  chevronDown: "M4.5 6.5 8 10l3.5-3.5",
  chevronRight: "M6.5 4.5 10 8l-3.5 3.5",
  plus: "M8 3.5v9M3.5 8h9",
  gear: "M8 5.75a2.25 2.25 0 1 0 0 4.5 2.25 2.25 0 0 0 0-4.5zM8 1.75v1.5M8 12.75v1.5M14.25 8h-1.5M3.25 8h-1.5M12.4 3.6l-1.06 1.06M4.66 11.34 3.6 12.4M12.4 12.4l-1.06-1.06M4.66 4.66 3.6 3.6",
  search: "M7 2.75a4.25 4.25 0 1 0 0 8.5 4.25 4.25 0 0 0 0-8.5zM10.2 10.2l3.3 3.3",
  arrowUp: "M8 12.75V3.5M4 7.25 8 3.25l4 4",
  stop: "",
  pin: "M9.75 2.25 13.75 6.25 11.5 7.25 9.5 9.25 9.25 12 4 6.75 6.75 6.5 8.75 4.5zM6.5 9.5 2.75 13.25",
  clock: "M8 2.25a5.75 5.75 0 1 0 0 11.5 5.75 5.75 0 0 0 0-11.5zM8 5v3.25l2 1.25",
  check: "M3.5 8.25 6.5 11.25 12.5 4.75",
  close: "M4 4l8 8M12 4l-8 8",
  more: "",
  eye: "M1.75 8S4 3.75 8 3.75 14.25 8 14.25 8 12 12.25 8 12.25 1.75 8 1.75 8zM8 6.25a1.75 1.75 0 1 0 0 3.5 1.75 1.75 0 0 0 0-3.5z",
  eyeOff: "M2.5 2.5l11 11M6.6 4C7 3.85 7.5 3.75 8 3.75c4 0 6.25 4.25 6.25 4.25a11 11 0 0 1-1.9 2.4M4.2 5.2A10.6 10.6 0 0 0 1.75 8S4 12.25 8 12.25c1 0 1.9-.25 2.7-.65",
  shield: "M8 1.75 13 3.75V8c0 3-2.25 5.25-5 6.25C5.25 13.25 3 11 3 8V3.75z",
  camera: "M2.25 5.25h2.5l1.25-1.75h4l1.25 1.75h2.5v7.5H2.25zM8 6.75a2.25 2.25 0 1 0 0 4.5 2.25 2.25 0 0 0 0-4.5z",
  paste: "M5.75 2.75h4.5v2h-4.5zM10.25 3.75h1.5v9.5h-7.5v-9.5h1.5",
  file: "M4 1.75h5l3 3v9.5H4zM9 1.75v3h3",
  chat: "M2.5 4.5A1.5 1.5 0 0 1 4 3h8a1.5 1.5 0 0 1 1.5 1.5v5A1.5 1.5 0 0 1 12 11H7.5l-3 2.5V11H4a1.5 1.5 0 0 1-1.5-1.5z",
  folder: "M2 4.5A1.5 1.5 0 0 1 3.5 3h2.6l1.4 1.5h5A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5z",
  list: "M6.5 4.5h7M6.5 8h7M6.5 11.5h7M3 4.5h.5M3 8h.5M3 11.5h.5",
  table: "M4 3h8a2 2 0 0 1 2 2v6a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2zM2 6.5h12M6.5 6.5V13",
  chart: "M3.5 13V8.5M8 13V3M12.5 13V6",
  filter: "M2.5 4.5h11M4.5 8h7M6.5 11.5h3",
  sort: "M5.25 6.25 8 3.5l2.75 2.75M5.25 9.75 8 12.5l2.75-2.75",
  star: "M8 2.5 9.47 6.28 13.52 6.51 10.38 9.07 11.41 12.99 8 10.8 4.59 12.99 5.62 9.07 2.48 6.51 6.53 6.28Z",
  bell: "M4 11V7.5a4 4 0 0 1 8 0V11l1.25 1.5H2.75zM6.75 14h2.5",
  key: "M5.5 7.75a2.75 2.75 0 1 0 0 5.5 2.75 2.75 0 0 0 0-5.5zM7.5 8.5 13 3M10.5 5.5l1.75 1.75",
  sliders: "M2.5 5h5M11 5h2.5M2.5 11h2M8.5 11h5M9.25 3.4a1.6 1.6 0 1 0 0 3.2 1.6 1.6 0 0 0 0-3.2zM6.25 9.4a1.6 1.6 0 1 0 0 3.2 1.6 1.6 0 0 0 0-3.2z",
  copy: "M7 5.5h5a1.5 1.5 0 0 1 1.5 1.5v5a1.5 1.5 0 0 1-1.5 1.5H7A1.5 1.5 0 0 1 5.5 12V7A1.5 1.5 0 0 1 7 5.5zM10.5 5.5v-2A1.5 1.5 0 0 0 9 2H4A1.5 1.5 0 0 0 2.5 3.5v5A1.5 1.5 0 0 0 4 10h1.5",
  link: "M6.75 9.25a2.75 2.75 0 0 0 3.9 0l2-2a2.75 2.75 0 0 0-3.9-3.9l-.75.75M9.25 6.75a2.75 2.75 0 0 0-3.9 0l-2 2a2.75 2.75 0 0 0 3.9 3.9l.75-.75",
  archive: "M3 3h10a1 1 0 0 1 1 1v1.5a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1zM3.25 6.5v5A1.5 1.5 0 0 0 4.75 13h6.5a1.5 1.5 0 0 0 1.5-1.5v-5M6.5 9.25h3",
  code: "M5.5 4.5 2 8l3.5 3.5M10.5 4.5 14 8l-3.5 3.5",
  minus: "M3.5 8h9",
  run: "M3 4.5 6.5 8 3 11.5M8.5 12h4.5",
  server: "M3.75 2.5h8.5A1.25 1.25 0 0 1 13.5 3.75v2A1.25 1.25 0 0 1 12.25 7h-8.5A1.25 1.25 0 0 1 2.5 5.75v-2A1.25 1.25 0 0 1 3.75 2.5zM3.75 9h8.5a1.25 1.25 0 0 1 1.25 1.25v2a1.25 1.25 0 0 1-1.25 1.25h-8.5A1.25 1.25 0 0 1 2.5 12.25v-2A1.25 1.25 0 0 1 3.75 9z",
  monitor: "M3.5 2.75h9a1.5 1.5 0 0 1 1.5 1.5v5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 9.25v-5a1.5 1.5 0 0 1 1.5-1.5zM5.75 13.5h4.5M8 10.75v2.75",
  phone: "M6.25 1.75h3.5a1.75 1.75 0 0 1 1.75 1.75v9a1.75 1.75 0 0 1-1.75 1.75h-3.5a1.75 1.75 0 0 1-1.75-1.75v-9a1.75 1.75 0 0 1 1.75-1.75zM7.25 12h1.5",
};

export function Icon({ name, size = 16, color, filled = false }: { name: IconName; size?: number; color?: string; filled?: boolean }) {
  const { c } = useTheme();
  const ink = color ?? c.ink;
  if (name === "stop") {
    return (
      <Svg width={size} height={size} viewBox="0 0 16 16">
        <Rect x={4.5} y={4.5} width={7} height={7} rx={1.5} fill={ink} />
      </Svg>
    );
  }
  if (name === "more") {
    return (
      <Svg width={size} height={size} viewBox="0 0 16 16">
        {[3.5, 8, 12.5].map((x) => (
          <Circle key={x} cx={x} cy={8} r={1.25} fill={ink} />
        ))}
      </Svg>
    );
  }
  return (
    <Svg width={size} height={size} viewBox="0 0 16 16">
      <Path d={PATHS[name]} stroke={ink} strokeWidth={1.5} strokeLinecap="round" strokeLinejoin="round" fill={filled ? ink : "none"} />
    </Svg>
  );
}
