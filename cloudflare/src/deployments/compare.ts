import { singleVersion, type Deployment } from "./model.ts";

export const DEPLOYMENT_BUCKET_MS = 300_000;
export const COMPARISON_WINDOWS = { "1h": 3_600_000, "6h": 21_600_000, "24h": 86_400_000 } as const;
export type ComparisonWindow = keyof typeof COMPARISON_WINDOWS;
export function isComparisonWindow(value: string): value is ComparisonWindow {
  return Object.hasOwn(COMPARISON_WINDOWS, value);
}
export type MetricRow = { readonly metric: string; readonly bucket_ms: number; readonly value: number };
export interface WindowBounds { readonly fromMs: number; readonly toMs: number }
export type Verdict = "improved" | "regressed" | "unchanged" | "insufficient-data" | "confounded";
export type MetricReasonCode = "application-truncated" | "application-unavailable" | "application-gap";
export const METRIC_REASON_CODES: readonly MetricReasonCode[] = ["application-truncated", "application-unavailable", "application-gap"];
export interface MetricComparison {
  readonly metric: string;
  readonly label: string;
  readonly unit: string;
  readonly before: number | null;
  readonly after: number | null;
  readonly delta: number | null;
  readonly deltaPercent: number | null;
  readonly verdict: Verdict;
  readonly supersededBy?: string;
  readonly reason?: string;
  readonly reasonCode?: MetricReasonCode;
  readonly basis?: "observed-work";
}
export type ReasonCode =
  | "unsettled" | "disabled" | "not-ready" | "expired" | "truncated" | "stale-history" | "split" | "baseline-missing" | "baseline-split" | "overlap" | "no-data";
export interface DeploymentComparison {
  readonly deploymentId: string;
  readonly window: ComparisonWindow;
  readonly before: WindowBounds;
  readonly after: WindowBounds;
  readonly readyAtMs: number;
  readonly spec: ComparisonSpec;
  readonly reasons: readonly string[];
  readonly reasonCodes: readonly ReasonCode[];
  readonly warnings: readonly string[];
  readonly metrics: readonly MetricComparison[];
}
export interface ComparisonSide extends WindowBounds {
  readonly deploymentId: string | null;
  readonly versionIds: readonly string[];
}
export interface ComparisonSpec {
  readonly before: ComparisonSide;
  readonly after: ComparisonSide;
}

export function comparisonBounds(atMs: number, window: ComparisonWindow): { before: WindowBounds; after: WindowBounds } {
  const duration = COMPARISON_WINDOWS[window];
  const end = Math.floor(atMs / DEPLOYMENT_BUCKET_MS) * DEPLOYMENT_BUCKET_MS;
  // Exclude the mixed deployment bucket and one complete warm-up bucket.
  const start = Math.ceil(atMs / DEPLOYMENT_BUCKET_MS) * DEPLOYMENT_BUCKET_MS + DEPLOYMENT_BUCKET_MS;
  return { before: { fromMs: end - duration, toMs: end }, after: { fromMs: start, toMs: start + duration } };
}

export type Buckets = ReadonlyMap<number, ReadonlyMap<string, number>>;
export function bucketRows(rows: readonly MetricRow[]): Buckets {
  const buckets = new Map<number, Map<string, number>>();
  for (const row of rows) {
    if (!Number.isFinite(row.value) || row.value < 0 || row.bucket_ms % DEPLOYMENT_BUCKET_MS !== 0) continue;
    const bucket = buckets.get(row.bucket_ms) ?? new Map<string, number>();
    bucket.set(row.metric, row.value);
    buckets.set(row.bucket_ms, bucket);
  }
  return buckets;
}

export const PROBE_MIN_PRESENT_SHARE = 0.75;

export function presentMean(buckets: Buckets, bounds: WindowBounds, metric: string): number | null {
  let sum = 0, present = 0, expected = 0;
  for (let at = bounds.fromMs; at < bounds.toMs; at += DEPLOYMENT_BUCKET_MS) {
    expected++;
    const value = buckets.get(at)?.get(metric);
    if (value === undefined) continue;
    sum += value;
    present++;
  }
  return present === 0 || present < expected * PROBE_MIN_PRESENT_SHARE || !Number.isFinite(sum) ? null : sum / present;
}

export function judge(before: number | null, after: number | null, floor: number, blocked: boolean): Pick<MetricComparison, "delta" | "deltaPercent" | "verdict"> {
  const delta = before === null || after === null ? null : after - before;
  const deltaPercent = delta === null || before === null || before === 0 ? null : delta / before * 100;
  const changed = delta !== null && Math.abs(delta) >= floor && (deltaPercent === null || Math.abs(deltaPercent) >= 10);
  const verdict: Verdict = delta === null ? "insufficient-data" : blocked ? "confounded" : changed ? delta > 0 ? "regressed" : "improved" : "unchanged";
  return { delta, deltaPercent, verdict };
}

export interface DeploymentGateInput {
  readonly deployment: Deployment;
  readonly deployments: readonly Deployment[];
  readonly window: ComparisonWindow;
  readonly now: number;
  readonly settleMs: number;
  readonly lastSuccessAtMs: number | null;
  readonly truncated: boolean;
  readonly enabled: boolean;
  readonly metricsSettled: boolean;
}

export interface DeploymentGate {
  readonly before: WindowBounds;
  readonly after: WindowBounds;
  readonly readyAtMs: number;
  readonly spec: ComparisonSpec;
  readonly reasons: string[];
  readonly reasonCodes: ReasonCode[];
  readonly warnings: string[];
  readonly block: (code: ReasonCode, text: string) => void;
}

export function gateDeployment(input: DeploymentGateInput): DeploymentGate {
  const { deployment, window } = input;
  const { before, after } = comparisonBounds(deployment.atMs, window);
  const readyAtMs = after.toMs + input.settleMs;
  const reasons: string[] = [];
  const reasonCodes: ReasonCode[] = [];
  const block = (code: ReasonCode, text: string) => { reasons.push(text); reasonCodes.push(code); };
  const warnings: string[] = [];
  if (!input.metricsSettled) block("unsettled", "No proof that both metric windows were collected after settlement; historical partial data is not a baseline.");
  if (!input.enabled) block("disabled", "Deployment polling is disabled.");
  if (input.now < readyAtMs) block("not-ready", "Waiting for the full post-deployment window and analytics settlement.");
  if (before.fromMs < input.now - 7 * 86_400_000) block("expired", "Five-minute metrics have expired; hourly rollups cannot safely isolate this deployment.");
  if (input.truncated) block("truncated", "Deployment history is truncated.");
  if (input.lastSuccessAtMs === null || input.lastSuccessAtMs < Math.min(after.toMs, input.now) || input.now - input.lastSuccessAtMs > 15 * 60_000) block("stale-history", "Deployment history has not been refreshed recently enough to exclude intervening releases.");
  if (!singleVersion(deployment)) block("split", "This deployment splits traffic between versions.");
  const previous = [...input.deployments].filter(item => item.atMs < deployment.atMs).sort((a, b) => b.atMs - a.atMs)[0];
  if (previous === undefined || previous.atMs > before.fromMs) block("baseline-missing", "The baseline does not contain one known, stable deployment.");
  else if (!singleVersion(previous)) block("baseline-split", "The baseline splits traffic between versions.");
  if (input.deployments.some(item => item.id !== deployment.id && item.atMs >= before.fromMs && item.atMs < after.toMs && item.id !== (previous?.atMs === before.fromMs ? previous.id : ""))) block("overlap", "Another deployment overlaps the comparison windows.");
  const previousSide = previous === undefined ? { deploymentId: null, versionIds: [] as string[] } : { deploymentId: previous.id, versionIds: previous.versions.map(version => version.id) };
  const spec: ComparisonSpec = {
    before: { ...previousSide, ...before },
    after: { deploymentId: deployment.id, versionIds: deployment.versions.map(version => version.id), ...after }
  };
  return { before, after, readyAtMs, spec, reasons, reasonCodes, warnings, block };
}
