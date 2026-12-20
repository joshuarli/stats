import assert from "node:assert/strict";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import test from "node:test";
import { EXIT, main } from "../../src/observe/client/cli.ts";

const TRACE_ID = "0123456789abcdef0123456789abcdef";

await test("observe trace prints application spans, releases and missing parents", async () => {
  const now = Date.UTC(2026, 10, 4, 2, 0);
  const detail = {
    traceId: TRACE_ID, rootPresent: false, truncated: false, invocations: [], occurrences: [],
    spans: [
      { eventId: "b-child", service: "service-b", release: "release-b", operation: "inventory.reserve", outcome: "ok", durationMs: 7, atMs: now - 4000, traceId: TRACE_ID, spanId: "bbbbbbbbbbbbbbbb", parentSpanId: "aaaaaaaaaaaaaaaa", missingParent: false },
      { eventId: "a-orphan", service: "service-a", release: "release-a", operation: "order.store", outcome: "error", durationMs: 12, atMs: now - 3000, traceId: TRACE_ID, spanId: "cccccccccccccccc", parentSpanId: "9999999999999999", missingParent: true }
    ]
  };
  const server = createServer((request, response) => {
    if (request.url === `/api/observe/traces/${TRACE_ID}`) {
      response.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify(detail));
      return;
    }
    response.writeHead(404).end();
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  try {
    const lines: string[] = [];
    const code = await main(["trace", TRACE_ID], { OBSERVE_URL: `http://127.0.0.1:${(server.address() as AddressInfo).port}/api/observe` }, line => lines.push(line), () => undefined, now);
    assert.equal(code, EXIT.ok);
    assert.deepEqual(lines, [
      "span inventory.reserve release=release-b span=bbbbbbbbbbbbbbbb parent=aaaaaaaaaaaaaaaa outcome=ok 7 ms",
      "span order.store release=release-a span=cccccccccccccccc parent=9999999999999999 outcome=error 12 ms  missing parent"
    ]);
    const json: string[] = [];
    assert.equal(await main(["trace", TRACE_ID, "--json"], { OBSERVE_URL: `http://127.0.0.1:${(server.address() as AddressInfo).port}/api/observe` }, line => json.push(line), () => undefined, now), EXIT.ok);
    assert.equal((JSON.parse(json.join("\n")) as { spans: { missingParent: boolean }[] }).spans[1]?.missingParent, true);
  } finally {
    await new Promise<void>(resolve => server.close(() => resolve()));
  }
});
