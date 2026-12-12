import assert from "node:assert/strict";
import { test } from "node:test";
import { migrateCandidateConfig } from "../../scripts/candidate-config.ts";

await test("the Analytics SQL binding takes its candidate name once", () => {
  const source = 'env: { ANALYTICS_SQL: bindings.analytics(), OTHER: bindings.text("x") }';
  const migrated = migrateCandidateConfig(source);
  assert.equal(migrated, 'env: { ANALYTICS_SQL: bindings.analyticsSql(), OTHER: bindings.text("x") }');
  assert.equal(migrateCandidateConfig(migrated), migrated);
});
