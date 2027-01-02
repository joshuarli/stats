import { describe, expect, it } from "vitest";
import { barState, selectedWindow, uptime } from "../src/client/service-metrics";

describe("service metrics", () => {
  it("classifies health bars and computes uptime over probes, not bars", () => {
    expect([{ probes: 0, up: 0 }, { probes: 4, up: 4 }, { probes: 4, up: 1 }, { probes: 2, up: 0 }].map(bar => barState({ atMs: 0, meanMs: null, ...bar }))).toEqual(["none", "up", "degraded", "down"]);
    expect(uptime([{ atMs: 0, probes: 3, up: 3, meanMs: 10 }, { atMs: 1, probes: 1, up: 0, meanMs: null }])).toBe(75);
    expect(uptime([{ atMs: 0, probes: 0, up: 0, meanMs: null }])).toBeNull();
  });

  it("follows a zoomed view and otherwise ends the range at now", () => {
    expect(selectedWindow("1h", null, 10_000_000)).toEqual({ fromMs: 10_000_000 - 3_600_000, toMs: 10_000_000 });
    expect(selectedWindow("1h", { fromMs: 5, toMs: 9 }, 10_000_000)).toEqual({ fromMs: 5, toMs: 9 });
  });
});
