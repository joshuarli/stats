import type { TimeWindow } from "./chart-data";
import { rangeMs, type Range } from "./state";
import type { HealthBar } from "../core/installation/service-health-model";

export function selectedWindow(range: Range, view: TimeWindow | null, now: number): TimeWindow {
  const toMs = view?.toMs ?? now;
  return { fromMs: view?.fromMs ?? toMs - rangeMs[range], toMs };
}

export type BarState = "up" | "degraded" | "down" | "none";

export function barState(bar: HealthBar): BarState {
  if (bar.probes === 0) return "none";
  if (bar.up === bar.probes) return "up";
  return bar.up === 0 ? "down" : "degraded";
}

export function uptime(bars: readonly HealthBar[]): number | null {
  const probes = bars.reduce((sum, bar) => sum + bar.probes, 0);
  return probes === 0 ? null : bars.reduce((sum, bar) => sum + bar.up, 0) / probes * 100;
}

