import { describe, expect, it } from "vitest";
import { decodeApplicationEvents, decodeApplicationSummary } from "../src/client/api.ts";
import { applicationTrack, nativeProjects } from "../src/client/pages/project/native-series.ts";
import type { ApplicationSummary, ApplicationTotals } from "../src/observe/application/telemetry.ts";
import { decodeCapabilities, type RuntimeCapabilities } from "../src/core/capabilities.ts";

const total: ApplicationTotals = { events: 2, failed: 0, cancelled: 0, requests: 1, requestDurationMsSum: 14, requestDurationMsMax: 14, status2xx: 1, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 34, durationMsMax: 20, firstAtMs: 1000, lastAtMs: 1001 };
const data: ApplicationSummary = { provenance: "application", fromMs: 1000, toMs: 4000, stepMs: 1000, totals: total, openIssues: 0, buckets: [{ ...total, atMs: 1000 }, { ...total, events: 4, atMs: 3000 }], operations: [], moreOperations: false };

describe("native project telemetry", () => {
  it("selects the declared project source independently of provider availability", () => {
    const capabilities: RuntimeCapabilities = { projectSource: "services", applicationEvents: true, analyticsCollection: false, cloudflareDeployments: false, tailEvents: false, infraMetrics: false };
    expect(nativeProjects(capabilities)).toBe(true);
    expect(nativeProjects({ ...capabilities, projectSource: "cloudflare" })).toBe(false);
    expect(decodeCapabilities(capabilities)).toEqual(capabilities);
    expect(() => decodeCapabilities({ ...capabilities, projectSource: undefined })).toThrow("invalid project source");
    expect(() => decodeCapabilities({ ...capabilities, projectSource: "unknown" })).toThrow("invalid project source");
  });
  it("decodes exact window counts and renders missing time buckets as gaps", () => {
    const decoded = decodeApplicationSummary(data);
    expect(applicationTrack(decoded, bucket => bucket.events)).toEqual({ times: [1000, 2000, 3000], values: [2, null, 4] });
    expect(applicationTrack({ ...decoded, buckets: [] }, bucket => bucket.events).values).toEqual([null, null, null]);
    expect(decodeApplicationSummary({ ...data, totals: null, buckets: [] }).totals).toBeNull();
  });
  it("reads events whole and rejects a response without them", () => {
    const record = { eventId: "e1", service: "web", receivedAtMs: 5, provenance: "application", event: { schemaVersion: 1, eventId: "e1", service: "web", release: "1.0.0", atMs: 4, operation: "work", outcome: "ok", durationMs: 2, work: { rows: 3 } } };
    expect(decodeApplicationEvents({ events: [record] })).toEqual([record]);
    expect(() => decodeApplicationEvents({ events: [{ ...record, event: null }] })).toThrow("expected an object");
    expect(() => decodeApplicationEvents({})).toThrow("expected an array");
  });
  it("rejects unsafe aggregates, buckets outside the window and excessive detail", () => {
    expect(() => decodeApplicationSummary({ ...data, totals: { ...total, events: Number.MAX_SAFE_INTEGER + 1 } })).toThrow("expected a nonnegative safe integer");
    expect(() => decodeApplicationSummary({ ...data, buckets: [{ ...total, atMs: 4000 }] })).toThrow("invalid application telemetry window");
    expect(() => decodeApplicationSummary({ ...data, buckets: Array.from({ length: 121 }, () => ({ ...total, atMs: 1000 })) })).toThrow("application telemetry exceeds response limits");
    expect(() => decodeApplicationSummary({ ...data, stepMs: 0 })).toThrow("invalid application telemetry window");
  });
});
