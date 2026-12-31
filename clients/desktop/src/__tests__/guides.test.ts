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

  it("keeps shipped priv/desktop_types in strict exact sync with the real Desktop shell ABI", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "helyx-abi-drift-"));
    try {
      const exportedTypeNames = (relPath: string): string[] => {
        const src = fs.readFileSync(path.join(DESKTOP_ROOT, relPath), "utf8");
        return [...src.matchAll(/^export\s+(?:type|interface)\s+(\w+)/gm)].map((m) => m[1]);
      };

      const regionTypes = exportedTypeNames("src/shell/regions.ts");
      const iconTypes = exportedTypeNames("src/shell/icons.tsx");
      const uiTypes = exportedTypeNames("src/shell/ui.tsx");
      expect(regionTypes).toContain("StageViewContribution");
      expect(regionTypes).toContain("ShellApi");
      expect(iconTypes).toContain("IconName");
      expect(uiTypes).toContain("MenuItem");

      const typeAssertions = [
        ...iconTypes.map((name) => `assertEq<Eq<ShippedIcons.${name}, RealIcons.${name}>>();`),
        ...regionTypes.map((name) => `assertEq<Eq<ShippedRegions.${name}, RealRegions.${name}>>();`),
        ...uiTypes.map((name) => `assertEq<Eq<ShippedUi.${name}, RealUi.${name}>>();`),
      ].join("\n");

      const checkFile = path.join(tmpDir, "abi-check.ts");
      const baseChecks = `
import type * as RealRegions from "${path.join(DESKTOP_ROOT, "src/shell/regions")}";
import type * as ShippedRegions from "${path.join(SHIPPED_TYPES_DIR, "regions")}";
import type * as RealIcons from "${path.join(DESKTOP_ROOT, "src/shell/icons")}";
import type * as ShippedIcons from "${path.join(SHIPPED_TYPES_DIR, "icons")}";
import type * as RealUi from "${path.join(DESKTOP_ROOT, "src/shell/ui")}";
import type * as ShippedUi from "${path.join(SHIPPED_TYPES_DIR, "ui")}";
import type * as RealInvoke from "${path.join(DESKTOP_ROOT, "src/lib/invoke")}";
import type * as ShippedInvoke from "${path.join(SHIPPED_TYPES_DIR, "invoke")}";

type Eq<A, B> = (<T>() => T extends A ? 1 : 2) extends (<T>() => T extends B ? 1 : 2) ? true : false;
declare function assertEq<T extends true>(): void;

// Catch any added or removed value export automatically.
assertEq<Eq<keyof typeof ShippedIcons, keyof typeof RealIcons>>();
assertEq<Eq<keyof typeof ShippedInvoke, keyof typeof RealInvoke>>();
assertEq<Eq<keyof typeof ShippedRegions, keyof typeof RealRegions>>();
assertEq<Eq<keyof typeof ShippedUi, keyof typeof RealUi>>();

// Every exported type and interface in the real shell sources.
${typeAssertions}

assertEq<Eq<typeof ShippedIcons.Icon, typeof RealIcons.Icon>>();

assertEq<Eq<typeof ShippedInvoke.InvokeError, typeof RealInvoke.InvokeError>>();
assertEq<Eq<typeof ShippedInvoke.invokeError, typeof RealInvoke.invokeError>>();

assertEq<Eq<typeof ShippedRegions.REGIONS, typeof RealRegions.REGIONS>>();
assertEq<Eq<ShippedRegions.Bridge, RealRegions.ShellApi["bridge"]>>();
assertEq<Eq<ShippedRegions.DesktopState, RealRegions.ShellApi["state"]>>();
assertEq<Eq<typeof ShippedRegions.INSPECTOR_ROWS, typeof RealRegions.INSPECTOR_ROWS>>();
assertEq<Eq<typeof ShippedRegions.createRegistry, typeof RealRegions.createRegistry>>();
assertEq<Eq<typeof ShippedRegions.isEmpty, typeof RealRegions.isEmpty>>();
assertEq<Eq<typeof ShippedRegions.safely, typeof RealRegions.safely>>();
assertEq<Eq<typeof ShippedRegions.threadFacts, typeof RealRegions.threadFacts>>();
assertEq<Eq<typeof ShippedRegions.rowFacets, typeof RealRegions.rowFacets>>();
assertEq<Eq<typeof ShippedRegions.initialStripValues, typeof RealRegions.initialStripValues>>();
assertEq<Eq<typeof ShippedRegions.applyStrip, typeof RealRegions.applyStrip>>();
assertEq<Eq<typeof ShippedRegions.stripModes, typeof RealRegions.stripModes>>();
assertEq<Eq<typeof ShippedRegions.modesAt, typeof RealRegions.modesAt>>();
assertEq<Eq<typeof ShippedRegions.currentOption, typeof RealRegions.currentOption>>();
assertEq<Eq<typeof ShippedRegions.optionsOf, typeof RealRegions.optionsOf>>();
assertEq<Eq<typeof ShippedRegions.turnFacts, typeof RealRegions.turnFacts>>();
assertEq<Eq<typeof ShippedRegions.inspectorBlocks, typeof RealRegions.inspectorBlocks>>();
assertEq<Eq<typeof ShippedRegions.pathOpener, typeof RealRegions.pathOpener>>();
assertEq<Eq<typeof ShippedRegions.visibleCommands, typeof RealRegions.visibleCommands>>();
assertEq<Eq<typeof ShippedRegions.prefDefaults, typeof RealRegions.prefDefaults>>();
assertEq<Eq<typeof ShippedRegions.searchSettings, typeof RealRegions.searchSettings>>();

assertEq<Eq<typeof ShippedUi.isMac, typeof RealUi.isMac>>();
assertEq<Eq<typeof ShippedUi.keys, typeof RealUi.keys>>();
assertEq<Eq<typeof ShippedUi.Dot, typeof RealUi.Dot>>();
assertEq<Eq<typeof ShippedUi.Ring, typeof RealUi.Ring>>();
assertEq<Eq<typeof ShippedUi.IconButton, typeof RealUi.IconButton>>();
assertEq<Eq<typeof ShippedUi.useDismiss, typeof RealUi.useDismiss>>();
assertEq<Eq<typeof ShippedUi.MenuItems, typeof RealUi.MenuItems>>();
assertEq<Eq<typeof ShippedUi.Menu, typeof RealUi.Menu>>();
assertEq<Eq<InstanceType<typeof ShippedUi.Guard>["props"], InstanceType<typeof RealUi.Guard>["props"]>>();
assertEq<Eq<InstanceType<typeof ShippedUi.Guard>["state"], InstanceType<typeof RealUi.Guard>["state"]>>();
assertEq<Eq<typeof ShippedUi.Guard.getDerivedStateFromError, typeof RealUi.Guard.getDerivedStateFromError>>();
assertEq<Eq<InstanceType<typeof ShippedUi.Guard>["componentDidCatch"], InstanceType<typeof RealUi.Guard>["componentDidCatch"]>>();
assertEq<Eq<InstanceType<typeof ShippedUi.Guard>["render"], InstanceType<typeof RealUi.Guard>["render"]>>();
assertEq<Eq<typeof ShippedUi.copyText, typeof RealUi.copyText>>();
`;
      fs.writeFileSync(checkFile, baseChecks, "utf8");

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

      // Meta-check: prove `assertEq<Eq<...>>()` actually fails compilation on a mismatch (including optional fields).
      fs.writeFileSync(
        checkFile,
        baseChecks +
          `\nassertEq<Eq<{ a: string; b?: number }, { a: string }>>();\nassertEq<Eq<"canvas", "threads">>();\n`,
        "utf8",
      );
      const neg = runTsc(tmpConfigPath, DESKTOP_ROOT);
      expect(neg.result.status).not.toBe(0);
      expect(neg.output).toContain("TS2344");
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
            "react-dom": [path.join(SHIPPED_TYPES_DIR, "react-dom.d.ts")],
            "@helyx/desktop-shell/shell/regions": [path.join(SHIPPED_TYPES_DIR, "regions.d.ts")],
            "@helyx/desktop-shell/shell/icons": [path.join(SHIPPED_TYPES_DIR, "icons.d.ts")],
            "@helyx/desktop-shell/shell/ui": [path.join(SHIPPED_TYPES_DIR, "ui.d.ts")],
            "@helyx/desktop-shell/lib/invoke": [path.join(SHIPPED_TYPES_DIR, "invoke.d.ts")],
          },
        },
        include: ["./**/*.ts", "./**/*.tsx", path.join(SHIPPED_TYPES_DIR, "assets.d.ts")],
      };
      const tsconfigPath = path.join(tmpDir, "tsconfig.json");
      fs.writeFileSync(tsconfigPath, JSON.stringify(tsconfig, null, 2), "utf8");

      // File without any `regions` import must still resolve supported asset modules and React fallback props.
      fs.writeFileSync(
        path.join(tmpDir, "assets_only.tsx"),
        `
import type { ComponentProps, ComponentPropsWithoutRef } from "react";
import "./screen.css";
import styles from "./panel.module.css";
import logoUrl from "./logo.png";
import iconUrl from "./mark.svg";
import fontUrl from "./mono.woff2";

type LinkOrButtonProps =
  | { kind: "link"; href: string; ref?: unknown }
  | { kind: "button"; onClick: () => void };
declare function LinkOrButton(props: LinkOrButtonProps): null;
export const _validLinkProps: ComponentPropsWithoutRef<typeof LinkOrButton> = {
  kind: "link",
  href: "/notes",
};

export function BrandBadge(props: ComponentProps<"button">) {
  return (
    <button {...props} className={styles.badge} onAnimationEnd={() => {}}>
      <img src={logoUrl} alt={iconUrl} data-font={fontUrl} />
      <svg role="img" aria-label="Mark" viewBox="0 0 16 16">
        <line x1="0" y1="0" x2="16" y2="16" strokeDasharray="2 2" />
      </svg>
      <input list="tags" />
    </button>
  );
}
`,
        "utf8",
      );

      // Valid standalone screen using hooks, nullable DOM ref, FC, IconButton, Guard, react-dom createPortal, InvokeError, and shell ABI.
      fs.writeFileSync(path.join(tmpDir, "screen.css"), ".screen-pad { padding: 16px; }\n", "utf8");
      const indexPath = path.join(tmpDir, "index.tsx");
      fs.writeFileSync(
        indexPath,
        `
import { useState, useEffect, useRef, type FC } from "react";
import { createPortal } from "react-dom";
import { Icon } from "@helyx/desktop-shell/shell/icons";
import { Dot, Guard, IconButton, copyText } from "@helyx/desktop-shell/shell/ui";
import { InvokeError } from "@helyx/desktop-shell/lib/invoke";
import { createRegistry, currentOption, type Product, type ScreenContribution, type ShellApi } from "@helyx/desktop-shell/shell/regions";
import "./screen.css";
import logoUrl from "./logo.png";

const HeaderBadge: FC<{ label: string }> = ({ label }) => <span>{label}</span>;

function NotesScreen({ api }: { api: ShellApi }) {
  const [text, setText] = useState("");
  const inputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    inputRef.current?.focus();
    void api.bridge.invoke<{ notes: string[] }>("notes.list").catch((err) => {
      if (err instanceof InvokeError) api.toast(err.code ?? err.message);
    });
  }, [api]);

  const portal = typeof document !== "undefined" ? createPortal(<Dot />, document.body) : null;

  return (
    <Guard name="Notes">
      <section className="screen-pad">
        <h1>
          <Icon name="check" small /> <HeaderBadge label="Notes" />
        </h1>
        <img src={logoUrl} alt="Logo" />
        <input ref={inputRef} inputMode="text" value={text} onChange={(e) => setText(e.target.value)} />
        <IconButton
          icon="check"
          label="Save"
          onClick={() => {
            void copyText(text);
            api.toast("Saved", { label: "Undo", onClick: () => setText("") });
            api.openChat({ prompt: "Summarize notes", newThread: true });
            api.openScreen("notes");
          }}
        />
        {portal}
      </section>
    </Guard>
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

export const _reg = createRegistry([product]);
export const _opt = currentOption;
`,
        "utf8",
      );

      const good = runTsc(tsconfigPath, tmpDir);
      expect(good.result.error, good.output || good.result.error?.message).toBeUndefined();
      expect(good.result.status, good.output || "standalone tsc failed").toBe(0);

      // Invalid screen, invalid union ComponentPropsWithoutRef, and unsupported asset imports must be rejected.
      fs.writeFileSync(
        path.join(tmpDir, "bad.tsx"),
        `
import type { ComponentPropsWithoutRef } from "react";
import { Icon } from "@helyx/desktop-shell/shell/icons";
import type { Product, ShellApi } from "@helyx/desktop-shell/shell/regions";
import unsupported from "./photo.jpg";
type LinkOrButtonProps = { kind: "link"; href: string } | { kind: "button"; onClick: () => void };
declare function LinkOrButton(props: LinkOrButtonProps): null;
export const badUnion: ComponentPropsWithoutRef<typeof LinkOrButton> = { kind: "link" };
export function Bad({ api }: { api: ShellApi }) {
  api.toast(unsupported, { label: 42, onClick: () => {} });
  return <Icon name="not_a_real_icon" />;
}
export const badProduct: Product = { id: "b", name: "B", workspace: "invalid" };
`,
        "utf8",
      );
      const bad = runTsc(tsconfigPath, tmpDir);
      expect(bad.result.status).not.toBe(0);
      expect(bad.output).toContain("not_a_real_icon");
      expect(bad.output).toContain("photo.jpg");
      expect(bad.output).toContain("LinkOrButtonProps");
      expect(bad.output).toContain("TS2322");
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
