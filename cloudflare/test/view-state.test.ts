import { createRoot, createSignal } from "solid-js";
import { describe, expect, it } from "vitest";
import { HOUR_MS, MINUTE_MS, RAW_STEP_MS } from "../src/limits";
import { createViewState, firstWiderRange, minimumZoomMs, type Range } from "../src/client/state";
import { statusFor } from "../src/client/status";

const now = 1_800_000_000_000;

function state() {
  const [range] = createSignal<Range>("1h");
  return createRoot(() => createViewState(range, () => now));
}

describe("view state", () => {
  it("offers the nearest wider range that has a sample", async () => {
    const signal = new AbortController().signal;
    const found = await firstWiderRange("1h", async range => range === "24h", signal);
    expect(found).toBe("24h");
    expect(await firstWiderRange("6h", async () => false, signal)).toBeNull();
    const aborted = new AbortController();
    aborted.abort();
    expect(await firstWiderRange("1h", async () => true, aborted.signal)).toBeNull();
  });

  it("derives the zoom floor from the tier the window reads", () => {
    expect(minimumZoomMs(now - 60_000, now)).toBe(2 * RAW_STEP_MS);
    expect(minimumZoomMs(now - 3 * 24 * HOUR_MS, now)).toBe(2 * MINUTE_MS);
    expect(minimumZoomMs(now - 30 * 24 * HOUR_MS, now)).toBe(2 * HOUR_MS);
  });

  it("rejects a selection below the current tier's floor", () => {
    const view = state();
    expect(view.zoomTo({ fromMs: now - 10_000, toMs: now })).toBe(false);
    expect(view.view()).toBeNull();
    expect(view.live()).toBe(true);
  });

  it("returns to live after zooming out to the preset range", () => {
    const view = state();
    expect(view.zoomTo({ fromMs: now - 600_000, toMs: now - 300_000 })).toBe(true);
    expect(view.live()).toBe(false);
    expect(view.view()).not.toBeNull();
    view.zoomOut();
    expect(view.view()).toBeNull();
    expect(view.live()).toBe(true);
    expect(view.canZoomOut()).toBe(false);
  });

  it("restores a paused view after zooming out", () => {
    const view = state();
    view.toggleLive();
    expect(view.live()).toBe(false);
    expect(view.view()).toBeNull();
    expect(view.zoomTo({ fromMs: now - 60_000, toMs: now - 30_000 })).toBe(true);
    view.zoomOut();
    expect(view.view()).toBeNull();
    expect(view.live()).toBe(false);
  });
});

describe("host status", () => {
  const host = { hostId: "h_0123456789abcdef0123456789abcdef", name: "box", createdAtMs: now, lastReceivedAtMs: now, revoked: false, online: false };

  it("follows the server's freshness for a host with a collection profile", () => {
    expect(statusFor({ ...host, online: true, freshness: "reporting" }, now).label).toBe("online");
    expect((["stale", "offline", "unknown", "awaiting-first-observation"] as const).map(freshness => statusFor({ ...host, freshness }, now).label)).toEqual(["stale", "offline", "unknown", "no samples"]);
    expect(statusFor({ ...host, revoked: true, freshness: "unknown" }, now).label).toBe("revoked");
    expect(statusFor({ ...host, revoked: true, retired: { atMs: now, reason: "destroyed" } }, now).label).toBe("retired");
  });

  it("keeps the earlier states for a host without one", () => {
    expect([statusFor({ ...host, online: true }, now).label, statusFor(host, now).label, statusFor(host, null).label]).toEqual(["online", "stale", "no samples"]);
  });
});
