import { record } from "./model.ts";
import { COMPARISON_WINDOWS, METRIC_REASON_CODES, type ComparisonSide, type ComparisonSpec, type ComparisonWindow, type DeploymentComparison, type MetricComparison, type MetricReasonCode, type ReasonCode, type Verdict, type WindowBounds } from "./compare.ts";

function number(value: unknown): number {
  if (typeof value !== "number" || !Number.isFinite(value)) throw new Error("invalid deployment number");
  return value;
}
function nullableNumber(value: unknown): number | null { return value === null ? null : number(value); }
function time(value: unknown): number {
  const result = number(value);
  if (!Number.isSafeInteger(result) || result < 0 || result > 8.64e15) throw new Error("invalid deployment time");
  return result;
}
function string(value: unknown, limit = 1000): string {
  if (typeof value !== "string" || value.length > limit) throw new Error("invalid deployment string");
  return value;
}
function array<T>(value: unknown, limit: number, decode: (item: unknown) => T): T[] {
  if (!Array.isArray(value) || value.length > limit) throw new Error("invalid deployment array");
  return value.map(decode);
}

const REASON_CODES: readonly ReasonCode[] = [
  "unsettled", "disabled", "not-ready", "expired", "truncated", "stale-history", "split", "baseline-missing", "baseline-split", "overlap",
  "no-data"
];

function decodeSide(value: unknown): ComparisonSide {
  const side = record(value);
  const deploymentId = side["deploymentId"] === null ? null : string(side["deploymentId"], 36);
  const fromMs = time(side["fromMs"]), toMs = time(side["toMs"]);
  if (toMs <= fromMs) throw new Error("invalid comparison side");
  return { deploymentId, versionIds: array(side["versionIds"], 2, item => string(item, 128)), fromMs, toMs };
}

function decodeSpec(value: unknown): ComparisonSpec {
  const spec = record(value);
  return { before: decodeSide(spec["before"]), after: decodeSide(spec["after"]) };
}

function metricReasonCode(value: unknown): MetricReasonCode {
  const code = METRIC_REASON_CODES.find(known => known === value);
  if (code === undefined) throw new Error("invalid metric reason code");
  return code;
}

function observedBasis(value: unknown): "observed-work" {
  if (value !== "observed-work") throw new Error("invalid metric basis");
  return value;
}

const VERDICTS: readonly Verdict[] = ["improved", "regressed", "unchanged", "insufficient-data", "confounded"];

export function decodeMetric(raw: unknown, unitLimit: number): MetricComparison {
  const metric = record(raw);
  const verdict = string(metric["verdict"]) as Verdict;
  if (!VERDICTS.includes(verdict)) throw new Error("invalid comparison verdict");
  return { metric: string(metric["metric"]), label: string(metric["label"]), unit: string(metric["unit"], unitLimit), before: nullableNumber(metric["before"]), after: nullableNumber(metric["after"]), delta: nullableNumber(metric["delta"]), deltaPercent: nullableNumber(metric["deltaPercent"]), verdict, ...(metric["supersededBy"] === undefined ? {} : { supersededBy: string(metric["supersededBy"], 64) }), ...(metric["reason"] === undefined ? {} : { reason: string(metric["reason"], 1000) }), ...(metric["reasonCode"] === undefined ? {} : { reasonCode: metricReasonCode(metric["reasonCode"]) }), ...(metric["basis"] === undefined ? {} : { basis: observedBasis(metric["basis"]) }) };
}

export function decodeDeploymentComparison(value: unknown, deploymentId: string, window: ComparisonWindow, limits: { readonly metricLimit: number; readonly unitLimit: number }): DeploymentComparison {
  const item = record(value);
  if (item["deploymentId"] !== deploymentId || item["window"] !== window) throw new Error("deployment comparison mismatch");
  const bounds = (value: unknown): WindowBounds => {
    const span = record(value);
    const fromMs = time(span["fromMs"]), toMs = time(span["toMs"]);
    if (toMs - fromMs !== COMPARISON_WINDOWS[window]) throw new Error("invalid comparison duration");
    return { fromMs, toMs };
  };
  const metrics = array(item["metrics"], limits.metricLimit, raw => decodeMetric(raw, limits.unitLimit));
  return { deploymentId, window, before: bounds(item["before"]), after: bounds(item["after"]), readyAtMs: time(item["readyAtMs"]), spec: decodeSpec(item["spec"]), reasons: array(item["reasons"], 20, value => string(value)), reasonCodes: array(item["reasonCodes"], 20, value => { const code = string(value, 32) as ReasonCode; if (!REASON_CODES.includes(code)) throw new Error("invalid comparison reason code"); return code; }), warnings: array(item["warnings"], 20, value => string(value)), metrics };
}
