// Fixed host module table provided to dynamically loaded product Desktop UI
// bundles so product screens share the shell's exact React instance and public
// helpers without bundling their own React copy.

import * as React from "react";
import * as ReactDOM from "react-dom";
import * as jsxRuntime from "react/jsx-runtime";
import * as invoke from "./invoke";
import * as icons from "../shell/icons";
import * as regions from "../shell/regions";
import * as ui from "../shell/ui";

export type HostRequire = (specifier: string) => unknown;

const HOST_MODULES: Readonly<Record<string, unknown>> = Object.freeze({
  react: React,
  "react/jsx-runtime": jsxRuntime,
  "react-dom": ReactDOM,
  "@helyx/desktop-shell/shell/icons": icons,
  "@helyx/desktop-shell/shell/ui": ui,
  "@helyx/desktop-shell/shell/regions": regions,
  "@helyx/desktop-shell/lib/invoke": invoke,
});

/** Resolves a supported external specifier for a runtime-loaded product bundle. */
export function resolveHostModule(specifier: string): unknown {
  if (Object.prototype.hasOwnProperty.call(HOST_MODULES, specifier)) {
    return HOST_MODULES[specifier];
  }
  throw new Error(`This Helyx.app does not provide module "${specifier}"`);
}
