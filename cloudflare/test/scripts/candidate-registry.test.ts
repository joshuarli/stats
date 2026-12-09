import assert from "node:assert/strict";
import { test } from "node:test";
import { resolveViteBeta } from "../../scripts/candidate-registry.ts";

const configured = "https://mirror.example/";
const upstream = "https://registry.npmjs.org/";
const beta = { version: "2.0.0-rc.10", dependencies: { miniflare: "5.20261203.0-beta" } };

await test("the candidate uses the configured beta when available", () => {
  assert.deepEqual(resolveViteBeta(configured, (name, selector, registry) => {
    assert.equal(name, "@cloudflare/vite-plugin");
    assert.equal(selector, "beta");
    assert.equal(registry, configured);
    return beta;
  }), { metadata: beta, registry: configured });
});

await test("a missing configured beta resolves to an exact upstream beta with provenance", () => {
  const registries: string[] = [];
  assert.deepEqual(resolveViteBeta(configured, (_, selector, registry) => {
    assert.equal(selector, "beta");
    registries.push(registry);
    if (registry === configured) throw new Error("no beta dist-tag");
    return beta;
  }), { metadata: beta, registry: upstream });
  assert.deepEqual(registries, [configured, upstream]);
});

await test("the candidate fails if neither registry resolves beta to an exact version", () => {
  assert.throws(() => resolveViteBeta(configured, (_, selector) => {
    assert.equal(selector, "beta");
    return { version: "latest" };
  }), /Cannot resolve @cloudflare\/vite-plugin@beta from https:\/\/mirror.example\/ or https:\/\/registry.npmjs.org\//u);
});
