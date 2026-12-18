import { defineConfig } from "@playwright/test";

// Unit tests import source modules directly, before esbuild can substitute the production origins.
Object.assign(globalThis, {
  __API_BASE__: "https://api.github.com",
  __GITHUB_ORIGIN__: "https://github.com",
});

export default defineConfig({
  testDir: "test",
  testMatch: "**/*.test.ts",
  quiet: true,
  reporter: "dot",
});
