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

for (const rows of [2, 8, 9, 10, 16, 17, 18, 33]) {
  test(`missing-history keeps the validity bitmap for ${rows - 1} retained rows`, async () => {
    const mask = new Uint8Array(Math.ceil(rows / 8));
    const values = BigUint64Array.from({ length: rows }, (_, row) => {
      if (row % 3 === 0 && row !== rows - 1) return 0n;
      mask[Math.floor(row / 8)]! |= 1 << (row % 8);
      return BigInt(row + 1);
    });
    const plain = Uint8Array.from({ length: rows }, (_, row) => row);
    const input = encodeColumns({
      metadata: { rows },
      tables: [{ name: "samples", rows, columns: [
        { name: "seq", type: "u64", values, validity: mask },
        { name: "absent", type: "f64", values: new Float64Array(rows), validity: new Uint8Array(mask.length) },
        { name: "plain", type: "u8", values: plain, validity: null },
      ] }],
    });
    const upstream = createServer((_request, response) => response.writeHead(200).end(input));
    await new Promise<void>(resolve => upstream.listen(0, "127.0.0.1", resolve));
    const address = upstream.address();
    assert.ok(address !== null && typeof address !== "string");
    let proxy: Awaited<ReturnType<typeof faultProxy>> | undefined;
    try {
      proxy = await faultProxy(`http://127.0.0.1:${address.port}`, "missing-history");
      const url = proxy.origin + "/history?query=1";
      const frame = decodeColumns(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()));
      const table = frame.tables[0]!;
      const expectedMask = new Uint8Array(Math.ceil((rows - 1) / 8));
      for (let row = 0; row < rows - 1; row++) {
        if (values[row] !== 0n) expectedMask[Math.floor(row / 8)]! |= 1 << (row % 8);
      }
      assert.deepEqual(frame.metadata, { rows });
      assert.equal(table.name, "samples");
      assert.equal(table.rows, rows - 1);
      const [seq, absent, unmasked] = table.columns;
      assert.equal(seq?.type, "u64");
      assert.deepEqual(seq?.values, values.slice(0, -1));
      assert.deepEqual(seq?.validity, expectedMask);
      assert.equal(absent?.type, "f64");
      assert.deepEqual(absent?.values, new Float64Array(rows - 1));
      assert.deepEqual(absent?.validity, new Uint8Array(expectedMask.length));
      assert.equal(unmasked?.type, "u8");
      assert.deepEqual(unmasked?.values, plain.slice(0, -1));
      assert.equal(unmasked?.validity, null);
      assert.ok(proxy.altered());
      assert.deepEqual(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()), input);
    } finally {
      await proxy?.stop();
      upstream.closeAllConnections();
      await new Promise<void>(resolve => upstream.close(() => resolve()));
    }
  });
}

for (const mode of ["missing-history", "corrupt-history"] as const) {
  test(`the ${mode} proxy rejects unusable fault inputs without claiming an alteration`, async () => {
    const single = encodeColumns({
      metadata: { test: true },
      tables: [{ name: "samples", rows: 1, columns: [
        { name: "cpuCount", type: "f64", values: Float64Array.of(2), validity: null },
      ] }],
    });
    const upstream = createServer((request, response) => {
      const body = request.url?.includes("invalid") ? Buffer.from("not a frame") : request.url?.includes("single") ? single : bytes;
      response.writeHead(200).end(body);
    });
    await new Promise<void>(resolve => upstream.listen(0, "127.0.0.1", resolve));
    const address = upstream.address();
    assert.ok(address !== null && typeof address !== "string");
    let proxy: Awaited<ReturnType<typeof faultProxy>> | undefined;
    try {
      proxy = await faultProxy(`http://127.0.0.1:${address.port}`, mode);
      for (const [query, diagnostic] of [["invalid", /stats columns:/], ["single", /history fault requires two rows/]] as const) {
        const refused: Response = await fetch(proxy.origin + "/history?" + query, { signal: AbortSignal.timeout(5000) });
        assert.equal(refused.status, 502);
        assert.match(await refused.text(), diagnostic);
        assert.equal(proxy.altered(), false);
      }
      const other = await fetch(proxy.origin + "/unrelated", { signal: AbortSignal.timeout(5000) });
      assert.deepEqual(new Uint8Array(await other.arrayBuffer()), bytes);
      assert.equal(proxy.altered(), false);

      const valid = proxy.origin + "/history?valid";
      const altered = new Uint8Array(await (await fetch(valid, { signal: AbortSignal.timeout(5000) })).arrayBuffer());
      assert.notDeepEqual(altered, bytes);
      assert.equal(proxy.altered(), true);
      assert.deepEqual(new Uint8Array(await (await fetch(valid, { signal: AbortSignal.timeout(5000) })).arrayBuffer()), bytes);
    } finally {
      await proxy?.stop();
      upstream.closeAllConnections();
      await new Promise<void>(resolve => upstream.close(() => resolve()));
    }
  });
}

const unusableTargets = [
  { name: "missing cpuCount", column: { name: "seq", type: "u64", values: BigUint64Array.of(1n, 2n), validity: null } },
  { name: "absent first row", column: { name: "cpuCount", type: "f64", values: Float64Array.of(0, 2), validity: Uint8Array.of(2) } },
  { name: "wrong cpuCount type", column: { name: "cpuCount", type: "u8", values: Uint8Array.of(1, 2), validity: null } },
  { name: "unchanged floating-point increment", column: { name: "cpuCount", type: "f64", values: Float64Array.of(2 ** 54, 2), validity: null } },
] as const;

for (const { name, column } of unusableTargets) {
  test(`corrupt-history refuses ${name} rather than claiming an alteration`, async () => {
    const unusable = encodeColumns({ metadata: { test: true }, tables: [{ name: "samples", rows: 2, columns: [column] }] });
    const upstream = createServer((request, response) => response.writeHead(200).end(request.url?.includes("unusable") ? unusable : bytes));
    await new Promise<void>(resolve => upstream.listen(0, "127.0.0.1", resolve));
    const address = upstream.address();
    assert.ok(address !== null && typeof address !== "string");
    let proxy: Awaited<ReturnType<typeof faultProxy>> | undefined;
    try {
      proxy = await faultProxy(`http://127.0.0.1:${address.port}`, "corrupt-history");
      const refused: Response = await fetch(proxy.origin + "/history?unusable", { signal: AbortSignal.timeout(5000) });
      assert.equal(refused.status, 502);
      assert.match(await refused.text(), /history corruption requires a present, mutable f64 cpuCount in the first row/);
      assert.equal(proxy.altered(), false);

      const url = proxy.origin + "/history?valid";
      const changed = decodeColumns(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()));
      assert.deepEqual(changed.tables[0]!.columns[0]!.values, Float64Array.of(3, 3, 4));
      assert.equal(proxy.altered(), true);
      assert.deepEqual(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()), bytes);
    } finally {
      await proxy?.stop();
      upstream.closeAllConnections();
      await new Promise<void>(resolve => upstream.close(() => resolve()));
    }
  });
}

test("corrupt-history keeps an absent same-named target in another table unchanged", async () => {
  const absent = Uint8Array.of(2);
  const original = encodeColumns({ metadata: { test: true }, tables: [
    { name: "present", rows: 2, columns: [{ name: "cpuCount", type: "f64", values: Float64Array.of(2, 3), validity: null }] },
    { name: "absent", rows: 2, columns: [{ name: "cpuCount", type: "f64", values: Float64Array.of(0, 4), validity: absent }] },
  ] });
  const upstream = createServer((_request, response) => response.writeHead(200).end(original));
  await new Promise<void>(resolve => upstream.listen(0, "127.0.0.1", resolve));
  const address = upstream.address();
  assert.ok(address !== null && typeof address !== "string");
  let proxy: Awaited<ReturnType<typeof faultProxy>> | undefined;
  try {
    proxy = await faultProxy(`http://127.0.0.1:${address.port}`, "corrupt-history");
    const url = proxy.origin + "/history?valid";
    const changed = decodeColumns(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()));
    assert.deepEqual(changed.tables[0]!.columns[0]!.values, Float64Array.of(3, 3));
    assert.deepEqual(changed.tables[1]!.columns[0]!.values, Float64Array.of(0, 4));
    assert.deepEqual(changed.tables[1]!.columns[0]!.validity, absent);
    assert.equal(proxy.altered(), true);
    assert.deepEqual(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()), original);
  } finally {
    await proxy?.stop();
    upstream.closeAllConnections();
    await new Promise<void>(resolve => upstream.close(() => resolve()));
  }
});

test("an interrupted upstream history response fails without consuming the fault", async () => {
  const upstream = createServer((request, response) => {
    if (request.url?.includes("truncated")) {
      response.writeHead(200, { "content-length": String(bytes.length) });
      response.write(bytes.subarray(0, Math.floor(bytes.length / 2)));
      setTimeout(() => response.destroy(), 25);
    } else {
      response.writeHead(200).end(bytes);
    }
  });
  await new Promise<void>(resolve => upstream.listen(0, "127.0.0.1", resolve));
  const address = upstream.address();
  assert.ok(address !== null && typeof address !== "string");
  let proxy: Awaited<ReturnType<typeof faultProxy>> | undefined;
  try {
    proxy = await faultProxy(`http://127.0.0.1:${address.port}`, "corrupt-history");
    await assert.rejects(fetch(proxy.origin + "/history?truncated", { signal: AbortSignal.timeout(2000) }), { name: "TypeError" });
    assert.equal(proxy.altered(), false);

    const url = proxy.origin + "/history?valid";
    const changed = decodeColumns(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()));
    assert.deepEqual(changed.tables[0]!.columns[0]!.values, Float64Array.of(3, 3, 4));
    assert.equal(proxy.altered(), true);
    assert.deepEqual(new Uint8Array(await (await fetch(url, { signal: AbortSignal.timeout(5000) })).arrayBuffer()), bytes);
  } finally {
    await proxy?.stop();
    upstream.closeAllConnections();
    await new Promise<void>(resolve => upstream.close(() => resolve()));
  }
});
