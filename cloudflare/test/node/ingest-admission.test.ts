import assert from "node:assert/strict";
import { test } from "node:test";
import { installSqlCounter } from "../../bench/sql-count.ts";
import { fixtureBytes, ingestRequest, openHarness, withHost, type Harness } from "./support.ts";

const counter = installSqlCounter();

async function newHost(harness: Harness, name: string): Promise<{ hostId: string; token: string }> {
  const result = await harness.core.createHost(name);
  assert.ok(result.ok);
  return result.value;
}

const samples = (harness: Harness, hostId: string): number => Number((harness.db.prepare("SELECT COUNT(*) AS n FROM samples WHERE host_id = ?").get(hostId) as { n: number | bigint }).n);
const windowCount = (harness: Harness, hostId: string): number => Number((harness.db.prepare("SELECT window_count AS n FROM hosts WHERE host_id = ?").get(hostId) as { n: number | bigint }).n);

await test("an admitted frame takes one write transaction, and a rejected credential or rate limit takes none and writes nothing", async () => {
  const harness = openHarness();
  try {
    const host = await newHost(harness, "admitted");
    const frame = withHost(fixtureBytes("frames/minimal.stb2"), host.hostId);
    const transactionsOf = async (request: Request): Promise<{ status: number; transactions: number; response: Response }> => {
      const before = counter.counts().transactions;
      const response = await harness.core.fetch(request);
      await response.arrayBuffer();
      return { status: response.status, transactions: counter.counts().transactions - before, response };
    };

    const first = await transactionsOf(ingestRequest(host.token, frame));
    assert.deepEqual({ status: first.status, transactions: first.transactions }, { status: 200, transactions: 1 });
    assert.equal(windowCount(harness, host.hostId), 1);
    for (let index = 1; index < 6; index += 1) assert.equal((await transactionsOf(ingestRequest(host.token, frame))).status, 200);
    assert.equal(windowCount(harness, host.hostId), 6);

    const stored = samples(harness, host.hostId);
    const limited = await transactionsOf(ingestRequest(host.token, frame));
    assert.deepEqual({ status: limited.status, transactions: limited.transactions, retryAfter: limited.response.headers.get("retry-after") }, { status: 429, transactions: 0, retryAfter: "60" });
    assert.equal(windowCount(harness, host.hostId), 6);
    assert.equal(samples(harness, host.hostId), stored);

    const wrong = await transactionsOf(ingestRequest("nft_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", frame));
    assert.deepEqual({ status: wrong.status, transactions: wrong.transactions }, { status: 401, transactions: 0 });

    const revoked = await newHost(harness, "revoked");
    assert.equal(await harness.core.revokeHost(revoked.hostId), true);
    const rejected = await transactionsOf(ingestRequest(revoked.token, withHost(fixtureBytes("frames/minimal.stb2"), revoked.hostId)));
    assert.deepEqual({ status: rejected.status, transactions: rejected.transactions }, { status: 401, transactions: 0 });
    assert.equal(samples(harness, revoked.hostId), 0);
    assert.equal(windowCount(harness, revoked.hostId), 0);
  } finally {
    harness.close();
  }
});
