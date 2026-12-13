import Svg, { Path } from "react-native-svg";
import { useTheme } from "../theme/ThemeProvider";

// Inky. The small drawing widens the eyes below 20 px.
// Keep the paths in sync with clients/desktop/src/shell/BrandMark.tsx.
const DRAWINGS = {
  full: {
    box: 24,
    body: "M2.16 12.96C4.08 10.56 3.84 6.96 8.16 4.32C12.24 1.92 18.72 2.4 20.88 6.72C22.8 10.56 21.36 14.88 18.48 17.76C15.84 20.4 12.72 21.36 12 19.92C11.28 18.48 14.16 16.8 12.96 16.08C11.76 15.36 6.96 22.32 5.04 20.16C3.36 18.24 9.84 13.68 7.92 13.2C6.72 12.72 3.36 17.28 1.92 15.84Q0.72 14.88 2.16 12.96Z",
    eyes: "M14.16 5.47a1.32 2.52 15 1 0-1.3 4.87a1.32 2.52 15 1 0 1.3-4.87ZM18.1 6.52a1.32 2.52 15 1 0-1.3 4.87a1.32 2.52 15 1 0 1.3-4.87Z",
  },
  micro: {
    box: 16,
    body: "M1.3 8.6C2.7 6.6 2.7 4.5 5.4 2.8C8.3 1 12.6 1.5 14 4.3C15.4 7 14.4 10 12.3 12C10.6 13.7 8.5 14.3 8 13.3C7.5 12.3 9.4 11.4 8.6 10.8C7.8 10.2 4.5 15 3.3 13.5C2.2 12.1 6.4 9.2 5.2 8.8C4.5 8.5 2.1 11.6 1.2 10.6Q.4 10 1.3 8.6Z",
    eyes: "M9.4 3.5a1 1.8 14 1 0-.8 3.5a1 1.8 14 1 0 .8-3.5ZM12.4 4.2a1 1.8 14 1 0-.8 3.5a1 1.8 14 1 0 .8-3.5Z",
  },
};

interface BrandMarkProps {
  /** The side in pt. Below 20, the micro mark shows. */
  size?: number;
  /** `ink`: one ink, for the chrome. `brand`: Inky in the fixed brand colors. */
  tone?: "ink" | "brand";
}

export function BrandMark({ size = 16, tone = "ink" }: BrandMarkProps) {
  const { c } = useTheme();
  const { box, body, eyes } = size < 20 ? DRAWINGS.micro : DRAWINGS.full;
  return (
    <Svg width={size} height={size} viewBox={`0 0 ${box} ${box}`} accessibilityElementsHidden importantForAccessibility="no-hide-descendants">
      {tone === "brand" ? (
        <>
          <Path d={body} fill={c.brandBody} />
          <Path d={eyes} fill={c.brandEyes} />
        </>
      ) : (
        <Path d={body + eyes} fill={c.ink} fillRule="evenodd" />
      )}
    </Svg>
  );
}

/** The wordmark: `Helyx` in weight 600, and the word of a product in weight 400. */
export const WORDMARK = { name: "Helyx", product: "Code" } as const;
