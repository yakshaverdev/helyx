import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";

const DESKTOP_ROOT = path.resolve(__dirname, "../..");
const GUIDE_PATH = path.resolve(DESKTOP_ROOT, "../../plugins/bundled/priv/guides/ui_screens.md");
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

describe("ui_screens.md Desktop examples", () => {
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

      const result = spawnSync(TSC_BIN, ["--noEmit", "-p", tmpConfigPath], {
        cwd: DESKTOP_ROOT,
        encoding: "utf8",
      });
      const output = `${result.stdout ?? ""}${result.stderr ?? ""}`.trim();
      expect(result.error, output || result.error?.message).toBeUndefined();
      expect(result.status, output || "tsc exited non-zero without diagnostics").toBe(0);
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
