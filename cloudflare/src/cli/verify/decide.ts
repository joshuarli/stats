import type { DeploymentComparison, ReasonCode } from "../../deployments/compare.ts";
import type { ServicePolicy } from "./policy.ts";

export type VerifyVerdict = "improved" | "unchanged" | "confounded" | "insufficient-data" | "pending" | "regressed";

export const PENDING_CODES: readonly ReasonCode[] = ["not-ready", "unsettled", "stale-history"];

export interface Reason {
  readonly code: string;
  readonly message: string;
}

export interface TargetReport {
  readonly metric: string;
  readonly direction: ServicePolicy["direction"];
  readonly floor: number;
  readonly minChangePercent: number;
  readonly before: number | null;
  readonly after: number | null;
  readonly delta: number | null;
  readonly deltaPercent: number | null;
  readonly verdict: VerifyVerdict;
}

export function isPending(comparison: DeploymentComparison, nowMs: number): boolean {
  return nowMs < comparison.readyAtMs || comparison.reasonCodes.some(code => PENDING_CODES.includes(code));
}

export type TargetRule = Pick<ServicePolicy, "metric" | "direction" | "floor" | "minChangePercent">;

export function judgeTarget(policy: TargetRule, source: { readonly before: number | null; readonly after: number | null; readonly verdict: VerifyVerdict }): TargetReport {
  const base = { metric: policy.metric, direction: policy.direction, floor: policy.floor, minChangePercent: policy.minChangePercent, before: source.before, after: source.after };
  const delta = source.before === null || source.after === null ? null : source.after - source.before;
  const deltaPercent = delta === null || source.before === null || source.before === 0 ? null : delta / source.before * 100;
  if (source.verdict === "confounded" || source.verdict === "insufficient-data" || source.verdict === "pending" || delta === null) {
    return { ...base, delta, deltaPercent, verdict: source.verdict === "confounded" || source.verdict === "pending" ? source.verdict : "insufficient-data" };
  }
  const material = Math.abs(delta) >= policy.floor && (deltaPercent === null || Math.abs(deltaPercent) >= policy.minChangePercent);
  if (!material) return { ...base, delta, deltaPercent, verdict: "unchanged" };
  const better = policy.direction === "decrease" ? delta < 0 : delta > 0;
  return { ...base, delta, deltaPercent, verdict: better ? "improved" : "regressed" };
}

export const EXIT_FOR_VERDICT: Readonly<Record<VerifyVerdict, 0 | 5 | 6 | 7>> = {
  improved: 0,
  unchanged: 6,
  confounded: 6,
  "insufficient-data": 5,
  pending: 5,
  regressed: 7
};
