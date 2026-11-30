import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const unit = readFileSync(fileURLToPath(new URL("./stats-direct-proxy.openrc", import.meta.url)), "utf8");

test("the direct proxy runs on the ctrs engine, not Docker Engine", () => {
  assert.doesNotMatch(unit, /\/usr\/bin\/docker/);
  assert.match(unit, /^command=\/usr\/local\/bin\/docker$/m);
  assert.match(unit, /^\s*need ctrs\b/m);
  assert.doesNotMatch(unit, /^\s*need [^#\n]*\bdocker\b/m);
});
