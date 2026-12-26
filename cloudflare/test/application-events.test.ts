import { describe, expect, it } from "vitest";
import { loadEvents, newestWindowStart, resultShares, toAppEvent } from "../src/client/pages/project/application-events.ts";
import { EVERY_EVENT, filterEvents } from "../src/client/pages/project/event-filter.ts";
import { serviceState } from "../src/client/pages/project/service-state.ts";
import type { ApplicationTotals } from "../src/observe/application/telemetry.ts";
import type { ExternalEvent, ExternalEventRecord } from "../src/observe/ingest/model.ts";

function record(id: string, event: Partial<ExternalEvent> = {}): ExternalEventRecord {
  return { eventId: id, service: "web", receivedAtMs: 1, provenance: "application", event: { schemaVersion: 1, eventId: id, service: "web", release: "1.0.0", atMs: 1, operation: "job", outcome: "ok", durationMs: 5, work: {}, ...event } };
}

describe("application events", () => {
  it("names the result a reader looks for and counts failures the way the summary does", () => {
    const results = [
      record("ok"),
      record("http", { work: { http_status: 200 } }),
      record("client", { outcome: "error", work: { http_status: 404 } }),
      record("server", { work: { http_status: 503 } }),
      record("exit", { outcome: "error", work: { exit_code: 2 } }),
      record("memory", { outcome: "error", work: { exit_code: 137 }, error: { code: "exit.memory_limit" } }),
      record("stopped", { outcome: "cancelled" })
    ].map(toAppEvent).map(event => [event.result, event.failed]);
    expect(results).toEqual([["ok", false], ["200", false], ["404", false], ["503", true], ["exit 2", true], ["out of memory", true], ["cancelled", false]]);
  });

  it("orders shares from success to failure", () => {
    const events = [record("a", { work: { http_status: 500 } }), record("b", { work: { http_status: 200 } }), record("c", { work: { http_status: 200 } }), record("d", { work: { http_status: 404 } })].map(toAppEvent);
    expect(resultShares(events).map(share => [share.result, share.count])).toEqual([["200", 2], ["404", 1], ["500", 1]]);
  });

  it("starts at the newest events that fit when a window holds more than can be read", () => {
    const bucket = (atMs: number, events: number) => ({ atMs, events }) as ApplicationTotals & { atMs: number };
    const summary = { fromMs: 0, buckets: [bucket(0, 50), bucket(10, 60), bucket(20, 30)] };
    expect(newestWindowStart(summary, 200)).toBe(0);
    expect(newestWindowStart(summary, 100)).toBe(10);
    expect(newestWindowStart(summary, 10)).toBe(20);
  });

  it("continues a full page from its last event without repeating it", async () => {
    const stored = Array.from({ length: 6001 }, (_, index) => record(`e${index}`, { atMs: index }));
    const starts: number[] = [];
    const events = await loadEvents({ fromMs: 0, toMs: 10_000, buckets: [] }, async window => {
      starts.push(window.fromMs);
      return stored.filter(entry => entry.event.atMs >= window.fromMs && entry.event.atMs < window.toMs).slice(0, window.limit);
    });
    expect(starts).toEqual([0, 4999]);
    expect(events).toHaveLength(6001);
    expect(events.at(-1)?.id).toBe("e6000");
  });

  it("lets a control ignore its own part of the filter", () => {
    const events = [record("a", { operation: "x" }), record("b", { operation: "x", outcome: "error" }), record("c", { operation: "y", atMs: 9 })].map(toAppEvent);
    const filter = { ...EVERY_EVENT, operation: "x", failed: true };
    const ids = (kept: ReturnType<typeof filterEvents>) => kept.map(event => event.id);
    expect(ids(filterEvents(events, filter))).toEqual(["b"]);
    expect(ids(filterEvents(events, filter, "failed"))).toEqual(["a", "b"]);
    expect(ids(filterEvents(events, { ...EVERY_EVENT, brush: { fromMs: 1, toMs: 9 } }))).toEqual(["a", "b"]);
  });
});

describe("service state", () => {
  const health = (status: "ok" | "down") => ({ status, reason: null, checks: [] }) as unknown as NonNullable<Parameters<typeof serviceState>[0]["health"]>;
  const work = (count: number, failures: number) => ({ count, failures, events: count });
  it("puts a failing probe before failing work, and does not judge a handful of events", () => {
    expect(serviceState({ health: health("down") }, work(100, 0)).health).toBe("critical");
    expect(serviceState({ health: health("ok") }, work(100, 30))).toEqual({ rank: 1, health: "critical", note: "work is failing" });
    expect(serviceState({ health: health("ok") }, work(100, 6)).health).toBe("elevated");
    expect(serviceState({ health: health("ok") }, work(3, 3)).health).toBe("ok");
    expect(serviceState({}, undefined)).toEqual({ rank: 4, health: undefined, note: "no data" });
  });
});
