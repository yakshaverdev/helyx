import { defineConfig } from "vitest/config";

// The unit tests run the logic of src/lib and the shell boundary in Node.
// They import no React Native module: the native edges are injected.
export default defineConfig({
  test: {
    include: [
      "src/__tests__/**/*.test.ts",
      "../../apps/coding_agent/clients/mobile/__tests__/**/*.test.ts",
    ],
    environment: "node",
  },
});
