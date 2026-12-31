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
  | "chat";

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
