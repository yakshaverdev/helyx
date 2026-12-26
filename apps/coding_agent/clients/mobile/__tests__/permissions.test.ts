import { expect, it, vi } from "vitest";
import { secureStorage } from "../../../../../clients/mobile/src/lib/secureStorage";
import { getPrefs, loadPrefs, resolveMode } from "../prefs";

vi.mock("../../../../../clients/mobile/src/lib/secureStorage", () => ({
  secureStorage: { get: vi.fn() },
}));

it("keeps the new-thread default separate from an invalid saved selection", async () => {
  vi.mocked(secureStorage.get).mockResolvedValueOnce(null);
  await loadPrefs();
  expect(getPrefs().permission).toBe("autoAcceptEdits");
  vi.mocked(secureStorage.get).mockResolvedValueOnce(JSON.stringify({ permission: "obsolete", worktree: false }));
  await loadPrefs();
  expect(getPrefs()).toEqual({ permission: "supervised", worktree: false });
  vi.mocked(secureStorage.get).mockResolvedValueOnce("{");
  await loadPrefs();
  expect(getPrefs().permission).toBe("supervised");
  expect(resolveMode("obsolete").id).toBe("supervised");
  expect(resolveMode(undefined).id).toBe("supervised");
  expect(resolveMode("autoAcceptEdits").id).toBe("autoAcceptEdits");
});
