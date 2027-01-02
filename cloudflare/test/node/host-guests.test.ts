import assert from "node:assert/strict";
import { test } from "node:test";
import type { HostSummary } from "../../src/core/installation/installation.ts";
import { openHarness, type Harness } from "./support.ts";

async function send<T>(harness: Harness, method: string, path: string, body?: unknown): Promise<{ status: number; body: T }> {
  const response = await harness.core.fetch(new Request(`https://installation${path}`, { method, ...(body === undefined ? {} : { headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }) }));
  return { status: response.status, body: (response.status === 204 ? null : await response.json()) as T };
}

await test("a virtual machine is registered as the guest of one machine", async () => {
  const harness = openHarness();
  try {
    const register = async (name: string) => (await send<{ hostId: string }>(harness, "POST", "/admin/hosts", { name })).body.hostId;
    const [metal, guest, other] = [await register("metal"), await register("guest"), await register("other")];
    const patch = (hostId: string, body: unknown) => send(harness, "PATCH", `/admin/hosts/${hostId}`, body);
    const listed = async () => Object.fromEntries((await send<{ hosts: HostSummary[] }>(harness, "GET", "/hosts")).body.hosts.map(host => [host.name, host.guestOf]));

    assert.deepEqual(await listed(), { metal: undefined, guest: undefined, other: undefined });
    assert.deepEqual(await patch(guest, { guestOf: metal }), { status: 200, body: { hostId: guest, guestOf: metal } });
    assert.deepEqual(await listed(), { metal: undefined, guest: metal, other: undefined });
    assert.equal((await patch(guest, { collection: null })).status, 200);
    assert.equal((await listed())["guest"], metal, "another setting leaves it alone");

    const refused = [[metal, { guestOf: metal }], [metal, { guestOf: other }], [other, { guestOf: guest }], [other, { guestOf: "h_missing" }], [other, { guestOf: 1 }], [other, { guestOf: metal, collection: null }]] as const;
    for (const [host, body] of refused) assert.equal((await patch(host, body)).status, 400, JSON.stringify(body));
    assert.equal((await patch(`h_${"0".repeat(32)}`, { guestOf: metal })).status, 404);

    assert.equal((await patch(guest, { guestOf: null })).status, 200);
    assert.equal((await patch(guest, { guestOf: metal })).status, 200);
    assert.equal((await send(harness, "DELETE", `/admin/hosts/${metal}/purge`)).status, 204);
    assert.deepEqual(await listed(), { guest: undefined, other: undefined });
  } finally { harness.close(); }
});
