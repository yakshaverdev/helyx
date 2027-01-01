// CI drift test keeping `plugins/bundled/priv/ui/catalog.json` in exact sync
// with `clients/shared/ui/types.ts`, Desktop `declarativeIcons.ts`,
// and `clients/shared/uiFallback.ts` (Desktop-only dependencies so CI runs cleanly in isolation).

import fs from "node:fs";
import path from "node:path";
import { describe, expect, it } from "vitest";
import {
  UI_ACTION_TYPES,
  UI_CATALOG_VERSION,
  UI_FIELD_TYPES,
  UI_ICONS,
  UI_MAX_DEPTH,
  UI_MAX_NODES,
  UI_NODE_TYPES,
  UI_TONES,
  UI_WORKSPACES,
} from "../../../shared/ui";
import { UI_SCHEMA_VERSION } from "../../../shared/uiFallback";
import { DESKTOP_UI_ICONS } from "../shell/declarativeIcons";

const CATALOG_PATH = path.resolve(__dirname, "../../../../plugins/bundled/priv/ui/catalog.json");

describe("Helyx.UI catalog.json drift check (Shared + Desktop)", () => {
  it("matches shared TypeScript schema unions and Desktop icon map exactly", () => {
    const catalog = JSON.parse(fs.readFileSync(CATALOG_PATH, "utf8")) as {
      version: number;
      bounds: { max_depth: number; max_nodes: number };
      workspaces: string[];
      node_types: string[];
      field_types: string[];
      action_types: string[];
      tones: string[];
      icons: string[];
    };

    expect(catalog.version).toBe(UI_CATALOG_VERSION);
    expect(catalog.version).toBe(UI_SCHEMA_VERSION);
    expect(UI_MAX_DEPTH).toBe(catalog.bounds.max_depth);
    expect(UI_MAX_NODES).toBe(catalog.bounds.max_nodes);
    expect([...UI_WORKSPACES]).toEqual(catalog.workspaces);
    expect([...UI_NODE_TYPES]).toEqual(catalog.node_types);
    expect([...UI_FIELD_TYPES]).toEqual(catalog.field_types);
    expect([...UI_ACTION_TYPES]).toEqual(catalog.action_types);
    expect([...UI_TONES]).toEqual(catalog.tones);
    expect([...UI_ICONS]).toEqual(catalog.icons);

    expect(Object.keys(DESKTOP_UI_ICONS).sort()).toEqual([...catalog.icons].sort());
  });
});
