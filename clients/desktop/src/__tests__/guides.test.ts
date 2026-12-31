import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";

const DESKTOP_ROOT = path.resolve(__dirname, "../..");
const GUIDE_PATH = path.resolve(DESKTOP_ROOT, "../../plugins/bundled/priv/guides/ui_screens.md");
const SHIPPED_TYPES_DIR = path.resolve(DESKTOP_ROOT, "../../plugins/bundled/priv/desktop_types");
const TSC_BIN = path.join(DESKTOP_ROOT, "node_modules", ".bin", "tsc");

function extractDesktopBlocks(markdown: string): Map<string, string> {
  const files = new Map<string, string>();
  const re = /`clients\/desktop\/([^`]+)`:\s*\n+```(?:tsx|ts)\n([\s\S]*?)\n```/g;
  for (const match of markdown.matchAll(re)) {
    const rel = match[1];
    if (rel.includes("..") || path.isAbsolute(rel)) {
      throw new Error(`Unsafe relative path in guide: ${rel}`);
    }
    files.set(rel, match[2]);
  }
  return files;
}

function runTsc(tsconfigPath: string, cwd: string) {
  const result = spawnSync(TSC_BIN, ["--noEmit", "-p", tsconfigPath], {
    cwd,
    encoding: "utf8",
  });
  const output = `${result.stdout ?? ""}${result.stderr ?? ""}`.trim();
  return { result, output };
}

describe("ui_screens.md Desktop examples and shipped desktop_types", () => {
  it("type-check cleanly against the real desktop shell types", () => {
    const markdown = fs.readFileSync(GUIDE_PATH, "utf8");
    const blocks = extractDesktopBlocks(markdown);
    expect(blocks.size).toBeGreaterThanOrEqual(2);

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "helyx-guide-ts-"));
    try {
      for (const [rel, code] of blocks) {
        const dest = path.join(tmpDir, rel);
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        fs.writeFileSync(dest, code, "utf8");
      }

      const desktopConfig = JSON.parse(fs.readFileSync(path.join(DESKTOP_ROOT, "tsconfig.json"), "utf8"));
      const paths: Record<string, string[]> = {};
      for (const [alias, targets] of Object.entries(desktopConfig.compilerOptions.paths as Record<string, string[]>)) {
        paths[alias] = targets.map((t) => path.resolve(DESKTOP_ROOT, t));
      }

      const tmpConfig = {
        compilerOptions: {
          ...desktopConfig.compilerOptions,
          paths,
          typeRoots: [path.join(DESKTOP_ROOT, "node_modules/@types")],
          types: ["node"],
        },
        include: ["**/*.ts", "**/*.tsx"],
      };
      const tmpConfigPath = path.join(tmpDir, "tsconfig.json");
      fs.writeFileSync(tmpConfigPath, JSON.stringify(tmpConfig, null, 2), "utf8");

      const { result, output } = runTsc(tmpConfigPath, DESKTOP_ROOT);
      expect(result.error, output || result.error?.message).toBeUndefined();
      expect(result.status, output || "tsc exited non-zero without diagnostics").toBe(0);
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("keeps shipped priv/desktop_types in exact sync with the real Desktop shell ABI", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "helyx-abi-drift-"));
    try {
      const checkFile = path.join(tmpDir, "abi-check.ts");
      fs.writeFileSync(
        checkFile,
        `
import type * as RealRegions from "${path.join(DESKTOP_ROOT, "src/shell/regions")}";
import type * as ShippedRegions from "${path.join(SHIPPED_TYPES_DIR, "regions")}";
import type * as RealIcons from "${path.join(DESKTOP_ROOT, "src/shell/icons")}";
import type * as ShippedIcons from "${path.join(SHIPPED_TYPES_DIR, "icons")}";
import type * as RealUi from "${path.join(DESKTOP_ROOT, "src/shell/ui")}";
import type * as ShippedUi from "${path.join(SHIPPED_TYPES_DIR, "ui")}";
import type * as RealInvoke from "${path.join(DESKTOP_ROOT, "src/lib/invoke")}";
import type * as ShippedInvoke from "${path.join(SHIPPED_TYPES_DIR, "invoke")}";

type Exact<A, B> = [A] extends [B] ? ([B] extends [A] ? true : never) : never;

type _IconName = Exact<ShippedIcons.IconName, RealIcons.IconName>;
type _IconFn = Exact<typeof ShippedIcons.Icon, typeof RealIcons.Icon>;

type _InvokeErrorCtor = Exact<typeof ShippedInvoke.InvokeError, typeof RealInvoke.InvokeError>;
type _InvokeErrorFn = Exact<typeof ShippedInvoke.invokeError, typeof RealInvoke.invokeError>;

type _WorkspaceMode = Exact<ShippedRegions.WorkspaceMode, RealRegions.WorkspaceMode>;
type _Region = Exact<ShippedRegions.Region, RealRegions.Region>;
type _ToastAction = Exact<ShippedRegions.ToastAction, RealRegions.ToastAction>;
type _OpenChatOptions = Exact<ShippedRegions.OpenChatOptions, RealRegions.OpenChatOptions>;
type _ShellApi = Exact<ShippedRegions.ShellApi, RealRegions.ShellApi>;
type _ScreenContribution = Exact<ShippedRegions.ScreenContribution, RealRegions.ScreenContribution>;
type _Product = Exact<ShippedRegions.Product, RealRegions.Product>;
type _Safely = Exact<typeof ShippedRegions.safely, typeof RealRegions.safely>;

type _UiKeys = Exact<typeof ShippedUi.keys, typeof RealUi.keys>;
type _UiDot = Exact<typeof ShippedUi.Dot, typeof RealUi.Dot>;
type _UiRing = Exact<typeof ShippedUi.Ring, typeof RealUi.Ring>;
type _UiCopyText = Exact<typeof ShippedUi.copyText, typeof RealUi.copyText>;
type _UiMenuItem = Exact<ShippedUi.MenuItem, RealUi.MenuItem>;

export type _AllChecks = [
  _IconName,
  _IconFn,
  _InvokeErrorCtor,
  _InvokeErrorFn,
  _WorkspaceMode,
  _Region,
  _ToastAction,
  _OpenChatOptions,
  _ShellApi,
  _ScreenContribution,
  _Product,
  _Safely,
  _UiKeys,
  _UiDot,
  _UiRing,
  _UiCopyText,
  _UiMenuItem,
];
`,
        "utf8",
      );

      const desktopConfig = JSON.parse(fs.readFileSync(path.join(DESKTOP_ROOT, "tsconfig.json"), "utf8"));
      const tmpConfig = {
        compilerOptions: {
          ...desktopConfig.compilerOptions,
          paths: {
            react: [path.join(DESKTOP_ROOT, "node_modules/@types/react/index.d.ts")],
            "react/jsx-runtime": [path.join(DESKTOP_ROOT, "node_modules/@types/react/jsx-runtime.d.ts")],
          },
          typeRoots: [path.join(DESKTOP_ROOT, "node_modules/@types")],
          types: ["node"],
        },
        include: ["abi-check.ts"],
      };
      const tmpConfigPath = path.join(tmpDir, "tsconfig.json");
      fs.writeFileSync(tmpConfigPath, JSON.stringify(tmpConfig, null, 2), "utf8");

      const { result, output } = runTsc(tmpConfigPath, DESKTOP_ROOT);
      expect(result.error, output || result.error?.message).toBeUndefined();
      expect(result.status, output || "shipped desktop_types drifted from real Desktop shell ABI").toBe(0);
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });

  it("type-checks standalone product screens with zero node_modules and catches real type errors", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "helyx-standalone-ts-"));
    try {
      const tsconfig = {
        compilerOptions: {
          target: "ES2022",
          lib: ["ES2022", "DOM", "DOM.Iterable"],
          module: "ESNext",
          moduleResolution: "bundler",
          jsx: "react-jsx",
          strict: true,
          noEmit: true,
          skipLibCheck: true,
          types: [],
          paths: {
            react: [path.join(SHIPPED_TYPES_DIR, "react.d.ts")],
            "react/jsx-runtime": [path.join(SHIPPED_TYPES_DIR, "react-jsx-runtime.d.ts")],
            "@helyx/desktop-shell/shell/regions": [path.join(SHIPPED_TYPES_DIR, "regions.d.ts")],
            "@helyx/desktop-shell/shell/icons": [path.join(SHIPPED_TYPES_DIR, "icons.d.ts")],
            "@helyx/desktop-shell/shell/ui": [path.join(SHIPPED_TYPES_DIR, "ui.d.ts")],
            "@helyx/desktop-shell/lib/invoke": [path.join(SHIPPED_TYPES_DIR, "invoke.d.ts")],
          },
        },
        include: ["./**/*.ts", "./**/*.tsx"],
      };
      const tsconfigPath = path.join(tmpDir, "tsconfig.json");
      fs.writeFileSync(tsconfigPath, JSON.stringify(tsconfig, null, 2), "utf8");

      // Valid standalone screen using hooks, JSX, Icon, InvokeError, toast action, openScreen, and openChat.
      const indexPath = path.join(tmpDir, "index.tsx");
      fs.writeFileSync(
        indexPath,
        `
import { useState, useEffect } from "react";
import { Icon } from "@helyx/desktop-shell/shell/icons";
import { Dot, copyText } from "@helyx/desktop-shell/shell/ui";
import { InvokeError } from "@helyx/desktop-shell/lib/invoke";
import type { Product, ScreenContribution, ShellApi } from "@helyx/desktop-shell/shell/regions";

function NotesScreen({ api }: { api: ShellApi }) {
  const [text, setText] = useState("");
  useEffect(() => {
    void api.bridge.invoke<{ notes: string[] }>("notes.list").catch((err) => {
      if (err instanceof InvokeError) api.toast(err.code ?? err.message);
    });
  }, [api]);

  return (
    <section className="screen-pad">
      <h1><Icon name="check" small /> Notes</h1>
      <Dot />
      <input value={text} onChange={(e) => setText(e.target.value)} />
      <button
        type="button"
        onClick={() => {
          void copyText(text);
          api.toast("Saved", { label: "Undo", onClick: () => setText("") });
          api.openChat({ prompt: "Summarize notes", newThread: true });
          api.openScreen("notes");
        }}
      >
        Save
      </button>
    </section>
  );
}

const notesScreen: ScreenContribution = { id: "notes", title: "Notes", icon: "list", component: NotesScreen };

export const product: Product = {
  id: "notes",
  name: "Notes",
  workspace: "canvas",
  chat: true,
  screens: [notesScreen],
};
`,
        "utf8",
      );

      const good = runTsc(tsconfigPath, tmpDir);
      expect(good.result.error, good.output || good.result.error?.message).toBeUndefined();
      expect(good.result.status, good.output || "standalone tsc failed").toBe(0);

      // Invalid screen must be rejected with real diagnostics.
      fs.writeFileSync(
        path.join(tmpDir, "bad.tsx"),
        `
import { Icon } from "@helyx/desktop-shell/shell/icons";
import type { Product, ShellApi } from "@helyx/desktop-shell/shell/regions";
export function Bad({ api }: { api: ShellApi }) {
  api.toast("x", { label: 42, onClick: () => {} });
  return <Icon name="not_a_real_icon" />;
}
export const badProduct: Product = { id: "b", name: "B", workspace: "invalid" };
`,
        "utf8",
      );
      const bad = runTsc(tsconfigPath, tmpDir);
      expect(bad.result.status).not.toBe(0);
      expect(bad.output).toContain("not_a_real_icon");
      expect(bad.output).toContain("TS2322");
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
