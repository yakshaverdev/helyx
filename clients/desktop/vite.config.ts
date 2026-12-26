/// <reference types="vitest/config" />
import { resolve } from "node:path";
import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

// Tauri expects a fixed port and no screen clearing (https://v2.tauri.app/start/frontend/vite/).
// The port is the `devUrl` of `src-tauri/tauri.conf.json`.
const host = process.env.TAURI_DEV_HOST;

export default defineConfig({
  plugins: [react()],
  clearScreen: false,
  resolve: {
    // Allow product modules outside `clients/desktop` (e.g. `apps/*/clients/desktop`) to resolve desktop deps.
    alias: {
      react: resolve(import.meta.dirname, "node_modules/react"),
      "react-dom": resolve(import.meta.dirname, "node_modules/react-dom"),
      vitest: resolve(import.meta.dirname, "node_modules/vitest"),
    },
  },
  server: {
    port: 5173,
    strictPort: true,
    host: host || false,
    hmr: host ? { protocol: "ws", host, port: 1421 } : undefined,
    watch: { ignored: ["**/src-tauri/**"] },
    // `../shared` holds pure TypeScript shared across clients; `../../apps` holds product views.
    fs: { allow: [".", "../shared", "../../apps"] },
  },
  envPrefix: ["VITE_", "TAURI_ENV_"],
  build: {
    target: "safari16",
    sourcemap: !!process.env.TAURI_ENV_DEBUG,
  },
  test: {
    environment: "node",
    include: [
      "src/__tests__/**/*.test.{ts,tsx}",
      "../../apps/coding_agent/clients/desktop/__tests__/**/*.test.{ts,tsx}",
    ],
  },
});
