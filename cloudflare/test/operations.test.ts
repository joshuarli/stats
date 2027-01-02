import { beforeEach, describe, expect, it } from "vitest";
import { HISTORY_KINDS } from "../src/limits";
import type { OperationMessage } from "../src/observe/producer/channel";
import { hostHistoryClass, type HostHistoryResolution } from "../src/operations";
import { frameFor, openReceiver, readAck, type Receiver } from "./support/receiver.ts";

type Operation = OperationMessage extends infer M ? M extends unknown ? Omit<M, "kind"> : never : never;
type Published = Operation | "invocation";
let receiver: Receiver;
let messages: Published[];

beforeEach(() => {
  messages = [];
  receiver = openReceiver(undefined, { invocation: () => { messages.push("invocation"); }, operation: summary => { messages.push(summary as Published); } });
});

const createHost = (name: string) => receiver.createHost(name);

async function invoke<T>(body: () => Promise<T>): Promise<{ result: T; published: Published[] }> {
  messages = [];
  const result = await body();
  return { result, published: messages.filter(message => message === "invocation" || message.operation !== "cleanup.retention") };
}

function only(published: readonly Published[]): Exclude<Published, "invocation"> {
  expect(published).toHaveLength(1);
  const message = published[0]!;
  if (message === "invocation") throw new Error("expected an operation message");
  return message;
}

const ingest = (token: string, body: Uint8Array<ArrayBuffer>) => invoke(() => receiver.post(token, body));

describe("host.ingest", () => {
  it("reports the counts of its acknowledgment and its rows in one message", async () => {
    const host = await createHost("counted");
    const body = frameFor("partial-acceptance", host.hostId);
    const first = await ingest(host.token, body);
    const ack = await readAck(first.result);
    const message = only(first.published);
    expect(message.operation).toBe("host.ingest");
    if (message.operation !== "host.ingest") return;
    expect(message.work.persisted).toBe(ack.accepted);
    expect(message.work.duplicate).toBe(ack.duplicates);
    expect(message.work.received).toBe(ack.accepted + ack.duplicates + ack.rejected.length);
    expect(message.work.rejected).toEqual({
      invalid_sample: ack.rejected.filter(entry => entry.code === "invalid_sample").length,
      too_old: ack.rejected.filter(entry => entry.code === "too_old").length,
      conflict: ack.rejected.filter(entry => entry.code === "conflict").length
    });
    expect(message.work.inputBytes).toBe(body.byteLength);
    expect(message.rows.written).toBeGreaterThan(ack.accepted);
  });

  it("reports a replay of the same batch as duplicates that persist nothing", async () => {
    const host = await createHost("replayed");
    const body = frameFor("linux-normal", host.hostId);
    const first = only((await ingest(host.token, body)).published);
    const replay = await ingest(host.token, body);
    const second = only(replay.published);
    expect(first.operation === "host.ingest" && first.work.persisted).toBe(2);
    expect(second.operation === "host.ingest" && second.work).toMatchObject({ received: 2, persisted: 0, duplicate: 2 });
    expect(await readAck(replay.result)).toEqual({ accepted: 0, duplicates: 2, rejected: [] });
    expect(second.rows.written).toBeLessThan(first.rows.written);
  });

  it("reports a request rejected before any sample was judged with received zero and the bytes it read", async () => {
    const host = await createHost("refused");
    const body = frameFor("linux-normal", host.hostId);
    const refused = await ingest((await createHost("other")).token, body);
    expect(refused.result.status).toBe(401);
    const message = only(refused.published);
    expect(message.operation === "host.ingest" && message.work).toEqual({ received: 0, persisted: 0, duplicate: 0, rejected: { invalid_sample: 0, too_old: 0, conflict: 0 }, inputBytes: body.byteLength });
    const malformed = await ingest(host.token, new Uint8Array([1, 2, 3]));
    expect(malformed.result.status).toBe(400);
    expect(only(malformed.published).operation).toBe("host.ingest");
  });

});

describe("history operations", () => {
  async function read(path: string, headers: Record<string, string> = {}) {
    return invoke(() => receiver.admin(path, { headers }));
  }

  it("records a host history read as rebuilt and its conditional repeat as hit-304", async () => {
    const host = await createHost("history");
    await ingest(host.token, frameFor("linux-normal", host.hostId));
    const path = `/hosts/${host.hostId}/history?range=1h&kind=summary`;
    const built = await read(path);
    expect(built.result.status).toBe(200);
    const rebuilt = only(built.published);
    expect(rebuilt).toMatchObject({ operation: "host.history", workloadClass: "raw:summary" });
    expect(rebuilt.operation === "host.history" && rebuilt.work.cache).toBe("rebuilt");
    expect(rebuilt.operation === "host.history" && rebuilt.work.outputBytes).toBe((await built.result.arrayBuffer()).byteLength);
    expect(rebuilt.operation === "host.history" && rebuilt.work.points).toBeGreaterThan(0);

    const repeat = await read(path, { "If-None-Match": built.result.headers.get("etag")! });
    expect(repeat.result.status).toBe(304);
    const hit = only(repeat.published);
    expect(hit.operation === "host.history" && hit.work).toEqual({ points: 0, cells: 0, outputBytes: 0, cache: "hit-304" });
    expect(hit.rows.statements).toBeGreaterThan(0);
    expect(hit.rows.written).toBe(0);
  });

  it("separates a bundle from a single kind", async () => {
    const host = await createHost("bundle");
    await ingest(host.token, frameFor("linux-normal", host.hostId));
    const bundle = only((await read(`/hosts/${host.hostId}/history?range=6h&kinds=summary,disks`)).published);
    expect(bundle).toMatchObject({ operation: "host.history", workloadClass: "raw:bundle" });
  });

  it("publishes a plain invocation mark for a history request that names no workload", async () => {
    const missing = await read("/hosts/h_00000000000000000000000000000000/history?range=1h");
    expect(missing.result.status).toBe(404);
    expect(missing.published).toEqual(["invocation"]);
  });

  it("keeps every workload class inside the closed bound", () => {
    const resolutions: HostHistoryResolution[] = ["raw", "1m", "1h"];
    const host = resolutions.flatMap(resolution => [...HISTORY_KINDS.map(kind => [kind]), [...HISTORY_KINDS]].map(kinds => hostHistoryClass(resolution, kinds)));
    expect(new Set(host).size).toBeLessThanOrEqual(24);
    for (const workloadClass of host) expect(workloadClass).toMatch(/^[a-z0-9][a-z0-9:_-]{0,31}$/u);
  });
});

describe("background operations", () => {
  it("records the expiry sweep with the rows it removed", async () => {
    const host = await createHost("retained");
    await ingest(host.token, frameFor("linux-normal", host.hostId));
    receiver.exec("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', 0, 0, 1, '{}')", host.hostId);
    messages = [];
    await receiver.core.alarm();
    const sweeps = messages.filter((message): message is Exclude<Published, "invocation"> => message !== "invocation" && message.operation === "cleanup.retention");
    const removing = sweeps.filter(message => message.operation === "cleanup.retention" && message.work.expired > 0);
    expect(removing).toHaveLength(1);
    const message = removing[0]!;
    expect(message.operation === "cleanup.retention" && message.work.backlog).toBe(0);
    expect(message.rows.statements).toBeGreaterThanOrEqual(5);
    expect(sweeps.every(sweep => sweep.rows.statements >= 5)).toBe(true);
  });
});