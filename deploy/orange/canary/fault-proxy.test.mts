import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { decodeColumns, encodeColumns } from "../../../cloudflare/src/binary/columns.ts";
import { faultProxy } from "./fault-proxy.mts";

const bytes = encodeColumns({
  metadata: { test: true },
  tables: [{ name: "samples", rows: 3, columns: [
    { name: "cpuCount", type: "f64", values: Float64Array.of(2, 3, 4), validity: null },
    { name: "seq", type: "u64", values: BigUint64Array.of(1n, 0n, 3n), validity: Uint8Array.of(5) },
    { name: "flag", type: "u8", values: Uint8Array.of(1, 2, 3), validity: null },
  ] }],
});

for (const mode of ["missing-history", "corrupt-history"] as const) {
  test(`the ${mode} proxy preserves typed columns and alters only one response`, async () => {
    const upstream = createServer((_request, response) => response.writeHead(200).end(bytes));
    await new Promise<void>(resolve => upstream.listen(0, "127.0.0.1", resolve));
    const address = upstream.address();
    assert.ok(address !== null && typeof address !== "string");
    let proxy: Awaited<ReturnType<typeof faultProxy>> | undefined;
    try {
      proxy = await faultProxy(`http://127.0.0.1:${address.port}`, mode);
      const url = proxy.origin + "/history?query=1";
      const first = decodeColumns(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer())).tables[0]!;
      assert.equal(first.rows, mode === "missing-history" ? 2 : 3);
      const [cpu, seq, flag] = first.columns;
      assert.equal(cpu?.type, "f64");
      assert.equal(seq?.type, "u64");
      assert.equal(flag?.type, "u8");
      assert.deepEqual(cpu?.values, mode === "missing-history" ? Float64Array.of(2, 3) : Float64Array.of(3, 3, 4));
      assert.deepEqual(seq?.values, mode === "missing-history" ? BigUint64Array.of(1n, 0n) : BigUint64Array.of(1n, 0n, 3n));
      assert.deepEqual(seq?.validity, Uint8Array.of(mode === "missing-history" ? 1 : 5));
      assert.deepEqual(flag?.values, mode === "missing-history" ? Uint8Array.of(1, 2) : Uint8Array.of(1, 2, 3));
      assert.ok(proxy.altered());
      assert.deepEqual(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()), bytes);
    } finally {
      await proxy?.stop();
      upstream.closeAllConnections();
      await new Promise<void>(resolve => upstream.close(() => resolve()));
    }
  });
}
