import { expect, test } from "@playwright/test";
import type { RepoGuidIndex } from "../../../src/domain/guid/repo-guid-index";
import { createChromeRepoIndexRepository } from "../../../src/infrastructure/clients/chrome-repo-index-client";
import { MemoryStorageArea } from "../../support/memory-storage-area";

test.describe("createChromeRepoIndexRepository", () => {
  test("saves queued metadata GUIDs after an ignored capacity failure", async () => {
    const repoIndex = createChromeRepoIndexRepository(new MemoryStorageArea({}, 100));

    // Metadata caching stays best effort, but a failed write must not discard later additions.
    await expect(
      Promise.all([
        repoIndex.saveGuids("api/o/r", { oversized: "x".repeat(100) }),
        repoIndex.saveGuids("api/o/r", { sha1: "g1" }),
      ]),
    ).resolves.toEqual([undefined, undefined]);
    expect(await repoIndex.loadGuids("api/o/r")).toEqual({ sha1: "g1" });
  });

  test("stores index data separately from metadata GUIDs", async () => {
    const repoIndex = createChromeRepoIndexRepository(new MemoryStorageArea());

    await repoIndex.saveGuids("api/o/r", { sha1: "g1" });
    await repoIndex.saveIndex("api/o/r", { treeSha: "tree-2", guids: { g2: "Assets/B.mat" } });

    expect(await repoIndex.loadGuids("api/o/r")).toEqual({ sha1: "g1" });
    expect(await repoIndex.loadIndex("api/o/r")).toEqual({
      treeSha: "tree-2",
      guids: { g2: "Assets/B.mat" },
    });
  });

  test("ignores a failed metadata write and keeps the prior value", async () => {
    const initial = { "metaGuids:api/o/r": { sha1: "g1" } };
    const repoIndex = createChromeRepoIndexRepository(new MemoryStorageArea(initial, JSON.stringify(initial).length));

    await expect(repoIndex.saveGuids("api/o/r", { sha2: "g2" })).resolves.toBeUndefined();
    expect(await repoIndex.loadGuids("api/o/r")).toEqual({ sha1: "g1" });
  });

  test("ignores a failed index write and keeps the prior value", async () => {
    const prior: RepoGuidIndex = { treeSha: "tree-1", guids: { g1: "Assets/A.cs" } };
    const initial = { "guidIndex:api/o/r": prior };
    const repoIndex = createChromeRepoIndexRepository(new MemoryStorageArea(initial, JSON.stringify(initial).length));

    await expect(
      repoIndex.saveIndex("api/o/r", {
        treeSha: "tree-2-that-exceeds-the-capacity",
        guids: { g2: "Assets/B.mat" },
      }),
    ).resolves.toBeUndefined();
    expect(await repoIndex.loadIndex("api/o/r")).toEqual({
      treeSha: "tree-1",
      guids: { g1: "Assets/A.cs" },
    });
  });
});
