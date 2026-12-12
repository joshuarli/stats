import assert from "node:assert/strict";
import { test } from "node:test";
import { migrateCandidateSource } from "../../scripts/candidate-config.ts";

await test("candidate sources take the renamed binding and Build Output version once", () => {
  const source = 'bindings.analytics(); a(".cloudflare/output/v0/workers/default"); b("output", "v0", "workers"); c(join(o, "v0/workers/default"))';
  const migrated = migrateCandidateSource(source);
  assert.equal(migrated, 'bindings.analyticsSql(); a(".cloudflare/output/v1/workers/default"); b("output", "v1", "workers"); c(join(o, "v1/workers/default"))');
  assert.equal(migrateCandidateSource(migrated), migrated);
});
