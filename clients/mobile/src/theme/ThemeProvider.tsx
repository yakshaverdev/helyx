// The palette of the app: `System`, `Light`, or `Dark`, the default `System`.
// Shadows follow the float vocabulary of `DESIGN.md`. No view uses a blur.

import { createContext, useContext, useMemo, type ReactNode } from "react";
import { Platform, useColorScheme, type ViewStyle } from "react-native";
import { dark, light, type Palette } from "./tokens";

export type Appearance = "system" | "light" | "dark";

export interface Theme {
  c: Palette;
  dark: boolean;
  /** The float shadow: popovers, menus, the ask card, the toast. */
  floatShadow: ViewStyle;
  /** The composer shadow: the border and almost no shadow. */
  composerShadow: ViewStyle;
}

function themeOf(isDark: boolean): Theme {
  const floatShadow: ViewStyle = Platform.select<ViewStyle>({
    ios: { shadowColor: isDark ? "#000000" : "#191817", shadowOpacity: isDark ? 0.65 : 0.18, shadowRadius: 14, shadowOffset: { width: 0, height: 10 } },
    default: { elevation: 6 },
  });
  const composerShadow: ViewStyle = Platform.select<ViewStyle>({
    ios: { shadowColor: "#000000", shadowOpacity: 0.05, shadowRadius: 1, shadowOffset: { width: 0, height: 1 } },
    default: { elevation: 1 },
  });
  return { c: isDark ? dark : light, dark: isDark, floatShadow, composerShadow };
}

const ThemeContext = createContext<Theme>(themeOf(false));

export function ThemeProvider({ appearance, children }: { appearance: Appearance; children: ReactNode }) {
  const scheme = useColorScheme();
  const isDark = appearance === "dark" || (appearance === "system" && scheme === "dark");
  const theme = useMemo(() => themeOf(isDark), [isDark]);
  return <ThemeContext.Provider value={theme}>{children}</ThemeContext.Provider>;
}

export function useTheme(): Theme {
  return useContext(ThemeContext);
}
