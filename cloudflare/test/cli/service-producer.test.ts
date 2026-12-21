import assert from "node:assert/strict";
import { test } from "node:test";
import { fakeOrigin, runCli, sendJson } from "./support.ts";

const HOST = `h_${"a".repeat(32)}`;
const registered = (name: string) => ({ name, hostIds: [HOST], healthUrl: null, unit: null, createdAtMs: 1_700_000_000_000 });
const PRODUCERS: Record<string, unknown> = {
  current: { producers: [{ name: "@stats/producer", version: "0.4.0", firstSeenAtMs: 1_700_000_100_000, lastSeenAtMs: 1_700_000_200_000 }, { name: "@stats/producer", version: "0.3.0", firstSeenAtMs: 1_699_000_000_000, lastSeenAtMs: 1_700_000_050_000 }] },
  older: { producers: [] }
};

function origin() {
  return fakeOrigin((request, response) => {
    const url = new URL(request.url ?? "/", "http://origin");
    const service = /^\/api\/v1\/services\/([a-z0-9-]+)(\/deployments)?$/u.exec(url.pathname);
    if (service !== null) {
      return service[2] === undefined
        ? sendJson(response, registered(service[1]!))
        : sendJson(response, { projectId: service[1], worker: "w", enabled: true, sync: null, versions: [], deployments: [], markers: [] });
    }
    const producers = /^\/api\/observe\/([a-z0-9-]+)\/external\/producers$/u.exec(url.pathname);
    if (producers !== null && PRODUCERS[producers[1]!] !== undefined) return sendJson(response, PRODUCERS[producers[1]!]);
    return sendJson(response, { error: { code: "not_found", message: url.pathname } }, 404);
  });
}

await test("service inspect names the newest producer package and version and lists the others", async () => {
  const fake = await origin();
  try {
    const json = await runCli(["service", "inspect", "--service", "current", "--origin", fake.origin, "--json"]);
    const { payload } = JSON.parse(json.stdout) as { payload: { producer: { state: string; name: string; version: string; lastSeenAtMs: number; versions: { version: string }[] } } };
    assert.equal(payload.producer.state, "reported");
    assert.equal(payload.producer.name, "@stats/producer");
    assert.equal(payload.producer.version, "0.4.0");
    assert.equal(payload.producer.lastSeenAtMs, 1_700_000_200_000);
    assert.deepEqual(payload.producer.versions.map(item => item.version), ["0.4.0", "0.3.0"]);
    const text = await runCli(["service", "inspect", "--service", "current", "--origin", fake.origin]);
    assert.match(text.stdout, /producer\s+@stats\/producer 0\.4\.0, last batch 2023-11-14T22:16:40\.000Z; also seen: @stats\/producer 0\.3\.0/u);
  } finally {
    await fake.close();
  }
});

await test("service inspect says the producer is unknown when no batch named it or the origin cannot say", async () => {
  const fake = await origin();
  try {
    for (const [service, detail] of [["older", /no batch in the last 7 days named its producer/u], ["unserved", /did not answer the producer read/u]] as const) {
      const json = await runCli(["service", "inspect", "--service", service, "--origin", fake.origin, "--json"]);
      const { payload } = JSON.parse(json.stdout) as { payload: { producer: { state: string; name: string | null; version: string | null; lastSeenAtMs: number | null; versions: unknown[]; detail: string } } };
      assert.deepEqual([payload.producer.state, payload.producer.name, payload.producer.version, payload.producer.lastSeenAtMs, payload.producer.versions], ["unknown", null, null, null, []]);
      assert.match(payload.producer.detail, detail);
      const text = await runCli(["service", "inspect", "--service", service, "--origin", fake.origin]);
      assert.match(text.stdout, /producer\s+unknown: /u);
    }
  } finally {
    await fake.close();
  }
});
