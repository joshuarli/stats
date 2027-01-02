import { beforeEach, describe, expect, it } from "vitest";
import { combineRollups, rollupFromRaw, type RawRow, type RollupPayload } from "../src/aggregate";
import { parseDelta } from "../src/delta";
import { encodeFrame } from "../src/ingest/encode.ts";
import { HOUR_MS, MINUTE_MS } from "../src/limits";
import type { Sample } from "../src/protocol";
import { arrivalMs, sampleAt } from "./support/samples.ts";
import { openReceiver, readAck, source, type DecodedAck, type Receiver } from "./support/receiver.ts";

interface IngestStep { readonly indices: readonly number[]; readonly bootId?: string; readonly system?: boolean }

const MIXED_SEQUENCE: readonly IngestStep[] = [
  { indices: [0, 1], system: true },
  { indices: [2, 3] },
  { indices: [4, 5] },
  { indices: [6, 7] },
  { indices: [6, 7] },
  { indices: [10, 11] },
  { indices: [8, 9] },
  { indices: [3, 4] },
  { indices: [12, 13], system: true },
  { indices: [14, 15] },
  { indices: Array.from({ length: 16 }, (_, index) => 16 + index) },
  { indices: [200, 201] },
  { indices: [202, 203] },
  { indices: [100, 101] },
  { indices: [300, 301], bootId: "11111111-2222-4333-8444-555555555555" },
  { indices: [302, 303], bootId: "11111111-2222-4333-8444-555555555555" }
];

const SYSTEM_INFO = { agent: "0.1.0", arch: "x86_64", cpu: { cores: 16, maxMhz: 5756, model: "AMD Ryzen 9 9950X 16-Core Processor", sockets: 1, threads: 32 }, hostname: "threadripper", kernel: "7.2.9-2-stable", os: "Alpine Linux edge" };

let receiver: Receiver;
let host: { hostId: string; token: string };
beforeEach(async () => {
  receiver = openReceiver();
  host = await receiver.createHost("load");
});

async function ingestBatch(step: IngestStep, nowMs: number): Promise<DecodedAck> {
  receiver.setNow(nowMs);
  const template = source("linux-normal").samples[0]!;
  return readAck(await receiver.post(host.token, encodeFrame({
    hostId: host.hostId, bootId: step.bootId ?? "3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f",
    ...(step.system === true ? { system: SYSTEM_INFO } : {}), samples: step.indices.map(index => sampleAt(template, index))
  })));
}

describe("host.ingest writes", () => {
  it("writes a replay of delivered samples as two rows or fewer", async () => {
    await ingestBatch({ indices: [0, 1] }, arrivalMs(1));
    const before = receiver.exec<{ changes: number }>("SELECT total_changes() AS changes")[0]!.changes;
    expect(await ingestBatch({ indices: [0, 1] }, arrivalMs(1))).toEqual({ accepted: 0, duplicates: 2, rejected: [] });
    expect(receiver.exec<{ changes: number }>("SELECT total_changes() AS changes")[0]!.changes - before).toBeLessThanOrEqual(2);
  });

  it("keeps every rollup equal to a rebuild from the stored samples once pending hours are finalized after late, replayed, rebooted, and backlog batches", async () => {
    let latest = 0;
    for (const step of MIXED_SEQUENCE) {
      latest = Math.max(latest, ...step.indices);
      await ingestBatch(step, arrivalMs(latest));
    }
    await receiver.core.alarm();
    const stored = receiver.exec<{ resolution: string; bucket_ms: number; coverage_ms: number; partial: number; payload: string }>("SELECT resolution, bucket_ms, coverage_ms, partial, payload FROM rollups WHERE host_id = ? ORDER BY resolution, bucket_ms", host.hostId);
      const rebuilt = (resolution: string, bucketMs: number, payload: RollupPayload | null) => {
        const row = stored.find(entry => entry.resolution === resolution && entry.bucket_ms === bucketMs);
        return payload === null ? row : { ...row, expected: { coverage_ms: payload.coverageMs, partial: payload.partial ? 1 : 0, payload: JSON.stringify(payload) } };
      };
      const minutes = stored.filter(entry => entry.resolution === "1m").map(entry => {
        const rows = receiver.exec<{ payload: string; delta: string }>("SELECT payload, delta FROM samples WHERE host_id = ? AND at_ms >= ? AND at_ms < ? ORDER BY mono_ms", host.hostId, entry.bucket_ms, entry.bucket_ms + MINUTE_MS);
        const raw: RawRow[] = rows.map(row => ({ sample: JSON.parse(row.payload) as Sample, delta: parseDelta(row.delta) }));
        return rebuilt("1m", entry.bucket_ms, rollupFromRaw(raw, entry.bucket_ms, MINUTE_MS));
      });
      const hours = stored.filter(entry => entry.resolution === "1h").map(entry => {
        const payloads = stored.filter(minute => minute.resolution === "1m" && minute.bucket_ms >= entry.bucket_ms && minute.bucket_ms < entry.bucket_ms + HOUR_MS).map(minute => JSON.parse(minute.payload) as RollupPayload);
        return rebuilt("1h", entry.bucket_ms, combineRollups(payloads, entry.bucket_ms, HOUR_MS));
      });
    expect(minutes.length).toBeGreaterThan(5);
    expect(hours.length).toBeGreaterThan(1);
    for (const entry of [...minutes, ...hours]) {
      const { expected, ...row } = entry as { expected: { coverage_ms: number; partial: number; payload: string }; coverage_ms: number; partial: number; payload: string };
      expect({ coverage_ms: row.coverage_ms, partial: row.partial, payload: row.payload }).toEqual(expected);
    }
  });

  it("counts a batch that persists nothing against the request window without marking the host received", async () => {
    for (let request = 0; request < 3; request += 1) await expect(ingestBatch({ indices: [request] }, arrivalMs(0) - 600_000)).rejects.toThrow(/400/);
    const stored = receiver.exec<{ window_count: number; last_received_at_ms: number | null }>("SELECT window_count, last_received_at_ms FROM hosts WHERE host_id = ?", host.hostId)[0]!;
    expect(stored).toEqual({ window_count: 3, last_received_at_ms: null });
  });
});