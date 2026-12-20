import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import test from "node:test";
import { createBindingProducer, formatTraceparent, parseTraceparent } from "../../../packages/producer/src/index.ts";
import { createObserveService } from "../../src/observe/core/service.ts";
import { handleApi } from "../../src/observe/http/api.ts";
import { decodeTrace } from "../../src/observe/client/decode.ts";
import { database } from "./support.ts";

function spanId(): string {
  for (;;) {
    const text = randomBytes(8).toString("hex");
    if (!/^0+$/u.test(text)) return text;
  }
}

function address(server: ReturnType<typeof createServer>): string {
  return `127.0.0.1:${(server.address() as AddressInfo).port}`;
}

async function listen(server: ReturnType<typeof createServer>): Promise<void> {
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
}

async function close(server: ReturnType<typeof createServer>): Promise<void> {
  await new Promise<void>(resolve => server.close(() => resolve()));
}

async function readBody(request: IncomingMessage): Promise<string> {
  let body = "";
  const decoder = new TextDecoder();
  for await (const chunk of request) body += decoder.decode(chunk as Uint8Array, { stream: true });
  return body + decoder.decode();
}

await test("two local services propagate W3C trace context through real HTTP and a receiver stores the parent spans", async () => {
  const baseNow = Date.now();
  const db = database();
  const receiver = createObserveService(db, { now: () => baseNow + 10_000, databaseBytes: () => 0 });
  const handleReceiver = async (request: IncomingMessage, response: ServerResponse): Promise<void> => {
    try {
      const url = new URL(request.url ?? "/", "http://receiver");
      const ingest = /^\/ingest\/observe\/([a-z][a-z0-9-]{0,31})\/batches$/u.exec(url.pathname);
      if (ingest !== null && request.method === "POST") {
        const body = await readBody(request);
        const reply = await handleApi(new Request("https://observe/ingest/observe/v1/batches", { method: "POST", headers: { "content-type": "application/json" }, body }), "/ingest/observe/v1/batches", receiver, ingest[1]!, baseNow + 10_000);
        response.writeHead(reply.status, { "content-type": "application/json" }).end(await reply.text());
        return;
      }
      const tracePath = /^\/api\/observe\/([a-z][a-z0-9-]{0,31})\/traces\/([0-9a-f]{32})$/u.exec(url.pathname);
      if (tracePath !== null && request.method === "GET") {
        const reply = await handleApi(new Request(`https://observe/traces/${tracePath[2]}`), `/traces/${tracePath[2]}`, receiver, tracePath[1]!, baseNow + 10_000);
        response.writeHead(reply.status, { "content-type": "application/json" }).end(await reply.text());
        return;
      }
      response.writeHead(404).end();
    } catch (error) {
      response.writeHead(500).end(String(error));
    }
  };
  const receiverServer = createServer((request, response) => { void handleReceiver(request, response); });
  await listen(receiverServer);
  const receiverUrl = `http://${address(receiverServer)}`;

  const postBatch = (service: string) => async (body: string, signal: AbortSignal): Promise<Response> =>
    fetch(`${receiverUrl}/ingest/observe/${service}/batches`, { method: "POST", headers: { "content-type": "application/json" }, body, signal });
  const producerA = createBindingProducer({ service: "service-a", release: "release-a", batchSize: 64, flushIntervalMs: 60_000, now: () => baseNow, postBatch: postBatch("service-a") });
  let producerB!: ReturnType<typeof createBindingProducer>;
  const seenByB: { traceId: string; parentSpanId: string; traceFlags: string }[] = [];
  let arrivals = 0;
  let openGate!: () => void;
  const gate = new Promise<void>(resolve => { openGate = resolve; });
  const handleServiceB = async (request: IncomingMessage, response: ServerResponse): Promise<void> => {
    request.resume();
    arrivals += 1;
    if (arrivals === 2) openGate();
    await gate;
    try {
      const parent = parseTraceparent(typeof request.headers.traceparent === "string" ? request.headers.traceparent : "");
      if (parent === null) { response.writeHead(400).end("invalid traceparent"); return; }
      seenByB.push({ traceId: parent.traceId, parentSpanId: parent.parentSpanId, traceFlags: parent.traceFlags });
      producerB.record({
        operation: "http.post.reserve", outcome: "ok", durationMs: 4, work: { http_status: 200 },
        trace: { traceId: parent.traceId, spanId: spanId(), parentSpanId: parent.parentSpanId }
      });
      response.writeHead(200, { "content-type": "text/plain" }).end("reserved");
    } catch (error) {
      response.writeHead(500).end(String(error));
    }
  };
  const serviceBServer = createServer((request, response) => { void handleServiceB(request, response); });
  await listen(serviceBServer);
  producerB = createBindingProducer({ service: "service-b", release: "release-b", batchSize: 64, flushIntervalMs: 60_000, now: () => baseNow, postBatch: postBatch("service-b") });
  const serviceBUrl = `http://${address(serviceBServer)}`;

  const handleServiceA = async (request: IncomingMessage, response: ServerResponse): Promise<void> => {
    request.resume();
    try {
      const parent = parseTraceparent(typeof request.headers.traceparent === "string" ? request.headers.traceparent : "");
      if (parent === null) { response.writeHead(400).end("invalid traceparent"); return; }
      const aSpan = spanId();
      producerA.record({
        operation: "http.get.order", outcome: "ok", durationMs: 3, work: { http_status: 200 },
        trace: { traceId: parent.traceId, spanId: aSpan, parentSpanId: parent.parentSpanId }
      });
      const outgoing = formatTraceparent(parent.traceId, aSpan, parent.traceFlags);
      assert.ok(outgoing !== null);
      const downstream = await fetch(`${serviceBUrl}/reserve`, { headers: { traceparent: outgoing } });
      await downstream.text();
      response.writeHead(downstream.status, { "content-type": "text/plain" }).end("ordered");
    } catch (error) {
      response.writeHead(500).end(String(error));
    }
  };
  const serviceAServer = createServer((request, response) => { void handleServiceA(request, response); });
  await listen(serviceAServer);
  const serviceAUrl = `http://${address(serviceAServer)}`;

  try {
    const requests = [
      { traceId: "11111111111111111111111111111111", callerSpan: "aaaaaaaaaaaaaaa1", flags: "01" },
      { traceId: "22222222222222222222222222222222", callerSpan: "aaaaaaaaaaaaaaa2", flags: "00" }
    ] as const;
    const responses = await Promise.all(requests.map(request => {
      const incoming = formatTraceparent(request.traceId, request.callerSpan, request.flags);
      assert.ok(incoming !== null);
      return fetch(`${serviceAUrl}/orders`, { headers: { traceparent: incoming } });
    }));
    for (const response of responses) {
      assert.equal(response.status, 200);
      assert.equal(await response.text(), "ordered");
    }
    await Promise.all([producerA.flush(), producerB.flush()]);
    await Promise.all([producerA.shutdown(), producerB.shutdown()]);

    assert.equal(seenByB.length, 2);
    const ids = db.rows<{ service: string; n: number }>("SELECT service, COUNT(*) AS n FROM observe_external_events GROUP BY service ORDER BY service").map(row => ({ service: row.service, n: row.n }));
    assert.deepEqual(ids, [{ service: "service-a", n: 2 }, { service: "service-b", n: 2 }]);

    for (const request of requests) {
      const reply = await fetch(`${receiverUrl}/api/observe/service-a/traces/${request.traceId}`);
      assert.equal(reply.status, 200);
      const detail = decodeTrace(await reply.json(), request.traceId);
      assert.equal(detail.spans.length, 2);
      assert.equal(new Set(detail.spans.map(span => span.eventId)).size, 2);
      assert.equal(new Set(detail.spans.map(span => span.spanId)).size, 2);
      const a = detail.spans.find(span => span.service === "service-a");
      const b = detail.spans.find(span => span.service === "service-b");
      assert.ok(a !== undefined && b !== undefined);
      assert.equal(a.release, "release-a");
      assert.equal(b.release, "release-b");
      assert.equal(a.traceId, request.traceId);
      assert.equal(b.traceId, request.traceId);
      assert.equal(a.operation, "http.get.order");
      assert.equal(b.operation, "http.post.reserve");
      assert.equal(a.parentSpanId, request.callerSpan);
      assert.equal(a.missingParent, true);
      assert.equal(b.parentSpanId, a.spanId);
      assert.equal(b.missingParent, false);
      const seen = seenByB.find(item => item.traceId === request.traceId);
      assert.deepEqual(seen, { traceId: request.traceId, parentSpanId: a.spanId, traceFlags: request.flags });
    }
    const traceOne = decodeTrace(await (await fetch(`${receiverUrl}/api/observe/service-a/traces/${requests[0].traceId}`)).json(), requests[0].traceId);
    const traceTwo = decodeTrace(await (await fetch(`${receiverUrl}/api/observe/service-a/traces/${requests[1].traceId}`)).json(), requests[1].traceId);
    assert.equal(traceOne.spans.some(span => span.traceId !== requests[0].traceId), false);
    assert.equal(traceTwo.spans.some(span => span.traceId !== requests[1].traceId), false);
    assert.equal(traceOne.spans.some(span => traceTwo.spans.some(other => other.spanId === span.spanId)), false);
  } finally {
    await close(serviceAServer);
    await close(serviceBServer);
    await close(receiverServer);
  }
});
