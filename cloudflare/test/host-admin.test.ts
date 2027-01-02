import { beforeEach, describe, expect, it } from "vitest";
import { openReceiver, type Receiver } from "./support/receiver.ts";

let receiver: Receiver;
beforeEach(() => { receiver = openReceiver(); });

describe("host administration", () => {
  it("rejects malformed admin calls without the raw exception", async () => {
    const headers = { "Content-Type": "application/json" };
    const invalidName = await receiver.admin("/admin/hosts", { method: "POST", headers, body: JSON.stringify({ name: "\u0000" }) });
    expect(invalidName.status).toBe(400);
    expect((await invalidName.json() as { error: { code: string } }).error.code).toBe("invalid_request");

    const invalidJson = await receiver.admin("/admin/hosts", { method: "POST", headers, body: "notjson" });
    expect(invalidJson.status).toBe(400);
    expect((await invalidJson.json() as { error: { code: string } }).error.code).toBe("invalid_request");

    const nullBody = await receiver.admin("/admin/hosts", { method: "POST", headers, body: "null" });
    expect(nullBody.status).toBe(400);

    const missing = await receiver.admin("/admin/hosts/h_00000000000000000000000000000000/rotate", { method: "POST" });
    expect(missing.status).toBe(404);
    expect((await missing.json() as { error: { code: string } }).error.code).toBe("not_found");
  });

  it("provisions, rotates, and revokes a host", async () => {
    const headers = { "Content-Type": "application/json" };
    const created = await receiver.admin("/admin/hosts", { method: "POST", headers, body: JSON.stringify({ name: "alpha" }) });
    expect(created.status).toBe(201);
    const host = await created.json() as { hostId: string; token: string; name: string };
    expect(host.hostId).toMatch(/^h_[0-9a-f]{32}$/u);
    expect(host.token).toMatch(/^nft_[A-Za-z0-9_-]{43}$/u);

    const list = await receiver.admin("/admin/hosts");
    const listText = await list.text();
    expect((JSON.parse(listText) as { hosts: { hostId: string }[] }).hosts.some(entry => entry.hostId === host.hostId)).toBe(true);
    expect(listText.includes(host.token)).toBe(false);

    const rotated = await receiver.admin(`/admin/hosts/${host.hostId}/rotate`, { method: "POST" });
    expect((await rotated.json() as { token: string }).token).not.toBe(host.token);
    const revoked = await receiver.admin(`/admin/hosts/${host.hostId}`, { method: "DELETE" });
    expect(revoked.status).toBe(204);
    const purged = await receiver.admin(`/admin/hosts/${host.hostId}/purge`, { method: "DELETE" });
    expect(purged.status).toBe(204);
    const after = await receiver.admin("/admin/hosts");
    expect((await after.json() as { hosts: { hostId: string }[] }).hosts.some(entry => entry.hostId === host.hostId)).toBe(false);
    const missing = await receiver.admin(`/admin/hosts/${host.hostId}/purge`, { method: "DELETE" });
    expect(missing.status).toBe(404);
  });
});