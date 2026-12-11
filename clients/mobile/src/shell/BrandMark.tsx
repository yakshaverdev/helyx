// Twin Turn, the mark of Helyx and of Helyx Code: two stems that change sides
// in one crossing. The front strand is the person. The back strand is the
// agent (`DESIGN.md`, Brand mark). The paths and the cut are the numbers of
// `clients/desktop/src/shell/BrandMark.tsx`.

import { useId } from "react";
import Svg, { Defs, Mask, Path, Rect } from "react-native-svg";
import { useTheme } from "../theme/ThemeProvider";

/** The two drawings: the 24 unit mark, and the micro mark on the 16 px grid. */
const DRAWINGS = {
  full: { box: 24, stroke: 3, cut: 6.6, front: "M7.5 3V6.25C7.5 10.5 16.5 13.5 16.5 17.75V21", back: "M16.5 3V6.25C16.5 10.5 7.5 13.5 7.5 17.75V21" },
  micro: { box: 16, stroke: 2, cut: 4.3, front: "M4.5 2.5V4.5C4.5 7.25 11.5 8.75 11.5 11.5V13.5", back: "M11.5 2.5V4.5C11.5 7.25 4.5 8.75 4.5 11.5V13.5" },
};

interface BrandMarkProps {
  /** The side in pt. Below 20, the micro mark shows. */
  size?: number;
  /** `ink`: one ink, for the chrome. `brand`: marigold and ultramarine, for a brand surface. */
  tone?: "ink" | "brand";
}

export function BrandMark({ size = 16, tone = "ink" }: BrandMarkProps) {
  const { c } = useTheme();
  const cut = `cut${useId().replace(/\W/g, "")}`;
  const { box, stroke, cut: gap, front, back } = size < 20 ? DRAWINGS.micro : DRAWINGS.full;
  const frontInk = tone === "brand" ? c.brandFront : c.ink;
  const backInk = tone === "brand" ? c.brandBack : c.ink;
  return (
    <Svg width={size} height={size} viewBox={`0 0 ${box} ${box}`} accessibilityElementsHidden importantForAccessibility="no-hide-descendants">
      <Defs>
        <Mask id={cut} maskUnits="userSpaceOnUse" x="0" y="0" width={box} height={box}>
          <Rect width={box} height={box} fill="#fff" />
          <Path d={front} stroke="#000" strokeWidth={gap} strokeLinecap="butt" fill="none" />
        </Mask>
      </Defs>
      <Path d={back} mask={`url(#${cut})`} stroke={backInk} strokeWidth={stroke} strokeLinecap="round" fill="none" />
      <Path d={front} stroke={frontInk} strokeWidth={stroke} strokeLinecap="round" fill="none" />
    </Svg>
  );
}

/** The wordmark: `Helyx` in weight 600, and the word of a product in weight 400. */
export const WORDMARK = { name: "Helyx", product: "Code" } as const;
