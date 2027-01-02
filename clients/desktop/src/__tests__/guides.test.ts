import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";

const DESKTOP_ROOT = path.resolve(__dirname, "../..");
const GUIDE_PATH = path.resolve(DESKTOP_ROOT, "../../plugins/bundled/priv/guides/ui_screens.md");
const EXAMPLES_WEB_DIR = path.resolve(DESKTOP_ROOT, "../../examples/web_surfaces/clients/web");
const WEB_SURFACE_TYPES = path.resolve(DESKTOP_ROOT, "../shared/webSurface/types.ts");
const TSC_BIN = path.join(DESKTOP_ROOT, "node_modules", ".bin", "tsc");

function extractWebSurfaceBlocks(markdown: string): Map<string, string> {
  const files = new Map<string, string>();
  const re = /`clients\/web\/([^`]+)`\):\s*\n+```(?:tsx|ts)\n([\s\S]*?)\n```/g;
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

describe("ui_screens.md Web Surface TypeScript examples", () => {
  it("type-check cleanly against the shared WebSurfaceBridgeWindow contract", () => {
    const markdown = fs.readFileSync(GUIDE_PATH, "utf8");
    const blocks = extractWebSurfaceBlocks(markdown);
    expect(blocks.size).toBeGreaterThanOrEqual(1);

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "helyx-guide-web-surface-"));
    try {
      for (const [rel, code] of blocks) {
        const dest = path.join(tmpDir, rel);
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        fs.writeFileSync(dest, code, "utf8");
      }

      // Ambient declaration matching the runtime `window.helyx` global and CSS side-effect imports.
      fs.writeFileSync(
        path.join(tmpDir, "helyx.d.ts"),
        `import type { WebSurfaceBridgeWindow } from ${JSON.stringify(WEB_SURFACE_TYPES)};
declare global {
  interface Window {
    readonly helyx: WebSurfaceBridgeWindow;
  }
}
export {};
`,
        "utf8",
      );
      fs.writeFileSync(path.join(tmpDir, "assets.d.ts"), `declare module "*.css";\n`, "utf8");

      // Also type-check both zero-Node example Web Surfaces (3D WebGL scene + interactive Kanban board).
      for (const surface of ["scene", "kanban"]) {
        const src = fs.readFileSync(path.join(EXAMPLES_WEB_DIR, surface, "index.ts"), "utf8");
        const dest = path.join(tmpDir, "examples", surface, "index.ts");
        fs.mkdirSync(path.dirname(dest), { recursive: true });
        fs.writeFileSync(dest, src, "utf8");
      }

      const tmpConfig = {
        compilerOptions: {
          target: "ES2022",
          lib: ["ES2022", "DOM", "DOM.Iterable"],
          module: "ESNext",
          moduleResolution: "bundler",
          strict: true,
          noEmit: true,
          skipLibCheck: true,
          types: [],
        },
        include: ["**/*.ts", "**/*.tsx", "helyx.d.ts"],
      };
      const tmpConfigPath = path.join(tmpDir, "tsconfig.json");
      fs.writeFileSync(tmpConfigPath, JSON.stringify(tmpConfig, null, 2), "utf8");

      const good = runTsc(tmpConfigPath, tmpDir);
      expect(good.result.error, good.output || good.result.error?.message).toBeUndefined();
      expect(good.result.status, good.output || "tsc exited non-zero without diagnostics").toBe(0);

      // Negative check: misusing window.helyx must fail strict type-checking.
      fs.writeFileSync(
        path.join(tmpDir, "bad.ts"),
        `window.helyx.toast(123 as unknown as number);
window.helyx.openChat({ prompt: 42 });
`,
        "utf8",
      );
      const bad = runTsc(tmpConfigPath, tmpDir);
      expect(bad.result.status).not.toBe(0);
      expect(bad.output).toContain("TS2345");
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
