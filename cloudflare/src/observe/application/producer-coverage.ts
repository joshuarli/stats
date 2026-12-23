import { INCIDENT_RULE, MAX_SILENT_PRODUCERS } from "../core/limits.ts";
import type { SilentProducer } from "./incident-model.ts";

export type ProducerCoverageState = "sufficient" | "insufficient" | "unknown";

/** Where the expected count came from: the service's `expectedProducers`, the window before the deployment, or the lifetimes of the last 24 hours. */
export type ProducerCoverageBasis = "declared" | "previous-window" | "recent-lifetimes";

export interface MissingProducers {
  readonly count: number;
  /** Missing producers that no frame in the read identifies, such as one that never reported. */
  readonly unidentified: number;
  /** Lifetimes that stopped without a final frame and were not replaced, longest silent first. */
  readonly producers: readonly SilentProducer[];
}

export interface ProducerCoverage {
  /** `unknown` when nothing says how many to expect, or when a producer without interval frames cannot be told from a missing one. */
  readonly state: ProducerCoverageState;
  readonly reason: string;
  readonly fromMs: number;
  readonly toMs: number;
  readonly expected: number | null;
  readonly basis: ProducerCoverageBasis | null;
  /** Producers known from interval frames. */
  readonly reported: number;
  /** Producers that sent events and no interval frames. */
  readonly unframed: number;
  readonly missing: MissingProducers;
}

export interface ProducerLifetime {
  readonly id: string;
  readonly startedAtMs: number;
  readonly lastReportedMs: number;
  readonly final: boolean;
}

/**
 * Lifetimes overdue at `nowMs` without a final frame that no later start accounts for, longest silent first.
 * Starts are first set against the lifetimes that ended with a final frame since, so a rolling restart cannot hide a dead instance.
 */
export function silentLifetimes(lifetimes: readonly ProducerLifetime[], nowMs: number): SilentProducer[] {
  const overdue = lifetimes.filter(lifetime => !lifetime.final && nowMs - lifetime.lastReportedMs > INCIDENT_RULE.silentAfterMs).sort((left, right) => right.lastReportedMs - left.lastReportedMs);
  const silent: SilentProducer[] = [];
  let replaced = 0;
  for (const { id, startedAtMs, lastReportedMs } of overdue) {
    const starts = lifetimes.filter(lifetime => lifetime.startedAtMs > lastReportedMs).length;
    const finals = lifetimes.filter(lifetime => lifetime.final && lifetime.lastReportedMs > lastReportedMs).length;
    if (starts - finals - replaced > 0) replaced++;
    else silent.push({ id, startedAtMs, lastReportedMs, silentMs: nowMs - lastReportedMs });
  }
  return silent.reverse();
}

export interface ProducerSpan {
  readonly id: string;
  readonly fromMs: number;
  readonly toMs: number;
}

/**
 * The fewest producers reporting at any moment of the window. A producer counts for `silentAfterMs` after each frame,
 * which leaves a restart time to report again and keeps an old and a new lifetime of one instance from counting as two for the whole window.
 */
export function fewestReporting(spans: readonly ProducerSpan[], fromMs: number, toMs: number): number {
  const byProducer = new Map<string, ProducerSpan[]>();
  for (const span of spans) {
    const own = byProducer.get(span.id);
    if (own === undefined) byProducer.set(span.id, [span]); else own.push(span);
  }
  const changes = new Map<number, number>([[fromMs, 0]]);
  const change = (atMs: number, by: number): void => { changes.set(atMs, (changes.get(atMs) ?? 0) + by); };
  for (const own of byProducer.values()) {
    let endMs = -Infinity;
    for (const span of [...own].sort((left, right) => left.fromMs - right.fromMs)) {
      const start = Math.max(span.fromMs, fromMs, endMs);
      const end = Math.min(span.toMs + INCIDENT_RULE.silentAfterMs, toMs);
      if (end <= start) continue;
      change(start, 1);
      change(end, -1);
      endMs = end;
    }
  }
  let reporting = 0;
  let fewest = Infinity;
  for (const [atMs, by] of [...changes].sort((left, right) => left[0] - right[0])) {
    if (atMs >= toMs) break;
    reporting += by;
    fewest = Math.min(fewest, reporting);
  }
  return Number.isFinite(fewest) ? fewest : 0;
}

export interface ProducerCoverageInput {
  readonly fromMs: number;
  readonly toMs: number;
  readonly expected: number | null;
  readonly basis: ProducerCoverageBasis;
  readonly reported: number;
  readonly unframed: number;
  /** Lifetimes that ended with a final frame so recently that a replacement may not have reported yet. */
  readonly restarting?: number;
  readonly silent: readonly SilentProducer[];
}

export function judgeProducerCoverage(input: ProducerCoverageInput): ProducerCoverage {
  const { fromMs, toMs, expected, reported, unframed, restarting = 0 } = input;
  const count = expected === null ? 0 : Math.max(expected - reported - unframed, 0);
  const identified = Math.min(count, input.silent.length);
  const producers = identified === 0 ? [] : input.silent.slice(-Math.min(identified, MAX_SILENT_PRODUCERS));
  const base = { fromMs, toMs, expected, basis: expected === null ? null : input.basis, reported, unframed, missing: { count, unidentified: count - identified, producers } };
  if (expected === null) return { ...base, state: "unknown", reason: "no expected producer count is declared, and no earlier producer with interval frames shows one" };
  const seen = `${reported + unframed} of ${expected} expected producers reported`;
  if (count === 0) return { ...base, state: "sufficient", reason: seen };
  if (unframed > 0) return { ...base, state: "unknown", reason: `${seen}, and an idle producer without interval frames looks the same as a missing one` };
  if (restarting >= count) return { ...base, state: "unknown", reason: `${seen}, and ${restarting} that ended cleanly may not have been replaced yet` };
  return { ...base, state: "insufficient", reason: seen };
}
