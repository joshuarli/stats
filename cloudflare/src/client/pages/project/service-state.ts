import type { Service } from "../../../core/installation/services.ts";
import type { ApplicationSummary } from "../../../observe/application/telemetry.ts";
import type { Health } from "../../health.ts";
import type { ResultShare } from "./application-events.ts";
import type { applicationOverview } from "./native-overview.ts";

const ELEVATED_PERCENT = 5;
const CRITICAL_PERCENT = 25;
const MIN_JUDGED_EVENTS = 20;
const UP_PERCENT = 99;
const DEGRADED_PERCENT = 95;

export type Work = Pick<ReturnType<typeof applicationOverview>, "count" | "failures" | "events">;

/** How bad a share of failures is, whatever the sample size. */
export function failingHealth(failed: number, events: number): Health | undefined {
  if (events === 0) return undefined;
  const share = failed / events * 100;
  return share >= CRITICAL_PERCENT ? "critical" : share >= ELEVATED_PERCENT ? "elevated" : "ok";
}

export function probeHealth(upPercent: number | null): Health | undefined {
  return upPercent === null ? undefined : upPercent >= UP_PERCENT ? "ok" : upPercent >= DEGRADED_PERCENT ? "elevated" : "critical";
}

export interface ServiceState {
  /** Lower is worse; the list leads with it. */
  readonly rank: number;
  readonly health: Health | undefined;
  readonly note: string;
}

/** One verdict per service: its probe first, then whether its work fails, then whether it says anything at all. */
export function serviceState(service: Pick<Service, "health" | "lifecycle">, work: Work | undefined): ServiceState {
  const probe = service.health;
  if (probe?.status === "down") {
    const status = probe.httpStatus ?? null;
    return { rank: 0, health: "critical", note: ["down", status === null ? "" : `answers ${status}`, probe.reason === `http ${status}` ? "" : probe.reason ?? ""].filter(part => part !== "").join(", ") };
  }
  if (probe?.status === "degraded") return { rank: 2, health: "elevated", note: probe.checks.map(check => `${check.name} ${check.status}`).join(", ") || "degraded" };
  const failing = work !== undefined && work.count >= MIN_JUDGED_EVENTS ? failingHealth(work.failures, work.count) : undefined;
  if (failing === "critical" || failing === "elevated") return { rank: failing === "critical" ? 1 : 2, health: failing, note: "work is failing" };
  if (probe?.status === "ok") return { rank: 3, health: "ok", note: "up" };
  if ((work?.events ?? 0) > 0) return { rank: 3, health: "ok", note: "running" };
  return { rank: 4, health: undefined, note: service.lifecycle === "finite" ? "idle" : "no data" };
}

/** Results as the summary counts them: by status class for HTTP, by outcome for other work. */
export function summaryShares(totals: NonNullable<ApplicationSummary["totals"]>): readonly ResultShare[] {
  return totals.requests > 0
    ? [{ result: "2xx", tone: "blue", count: totals.status2xx }, { result: "3xx", tone: "aqua", count: totals.status3xx }, { result: "4xx", tone: "violet", count: totals.status4xx }, { result: "5xx", tone: "critical", count: totals.status5xx }]
    : [{ result: "ok", tone: "blue", count: totals.events - totals.failed }, { result: "cancelled", tone: "ghost", count: totals.cancelled }, { result: "failed", tone: "critical", count: totals.failed - totals.cancelled }];
}
