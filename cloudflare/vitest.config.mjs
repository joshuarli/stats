import { defineConfig } from "vitest/config";
import { inventory } from "./scripts/test-suites.ts";

export default defineConfig({
  test: { include: inventory().filter(test => test.runner === "vitest").map(test => test.file), testTimeout: 30_000 }
});
