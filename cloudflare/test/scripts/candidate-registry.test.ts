import assert from "node:assert/strict";
import { test } from "node:test";
import { resolveViteCandidate } from "../../scripts/candidate-registry.ts";

const configured = "https://mirror.example/";
const upstream = "https://registry.npmjs.org/";
const stable = { version: "2.0.3", dependencies: { miniflare: "5.20261208.1" } };

await test("the candidate uses the configured latest when available", () => {
  assert.deepEqual(resolveViteCandidate(configured, (name, selector, registry) => {
    assert.equal(name, "@cloudflare/vite-plugin");
    assert.equal(selector, "latest");
    assert.equal(registry, configured);
    return stable;
  }), { metadata: stable, registry: configured });
});

await test("a missing configured latest resolves to an exact upstream version with provenance", () => {
  const registries: string[] = [];
  assert.deepEqual(resolveViteCandidate(configured, (_, selector, registry) => {
    assert.equal(selector, "latest");
    registries.push(registry);
    if (registry === configured) throw new Error("no latest dist-tag");
    return stable;
  }), { metadata: stable, registry: upstream });
  assert.deepEqual(registries, [configured, upstream]);
});

await test("the candidate fails if neither registry resolves latest to an exact version", () => {
  assert.throws(() => resolveViteCandidate(configured, (_, selector) => {
    assert.equal(selector, "latest");
    return { version: "latest" };
  }), /Cannot resolve @cloudflare\/vite-plugin@latest from https:\/\/mirror.example\/ or https:\/\/registry.npmjs.org\//u);
});
