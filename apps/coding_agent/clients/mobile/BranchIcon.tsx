import Svg, { Circle, Path } from "react-native-svg";
import { useTheme } from "../../../../clients/mobile/src/theme/ThemeProvider";

/** The branch icon of the Worktree badge: a 16 unit line icon. */
export function BranchIcon({ size = 14 }: { size?: number }) {
  const { c } = useTheme();
  return (
    <Svg width={size} height={size} viewBox="0 0 16 16">
      <Circle cx={4.5} cy={3.5} r={1.5} stroke={c.ink2} strokeWidth={1.5} fill="none" />
      <Circle cx={4.5} cy={12.5} r={1.5} stroke={c.ink2} strokeWidth={1.5} fill="none" />
      <Circle cx={11.5} cy={5.5} r={1.5} stroke={c.ink2} strokeWidth={1.5} fill="none" />
      <Path d="M4.5 5v6M11.5 7c0 2.5-3 3-7 4" stroke={c.ink2} strokeWidth={1.5} strokeLinecap="round" fill="none" />
    </Svg>
  );
}
