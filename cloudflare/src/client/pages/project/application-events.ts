import type { ApplicationSummary } from "../../../observe/application/telemetry.ts";
import type { ExternalEvent, ExternalEventRecord } from "../../../observe/ingest/model.ts";

export type ResultTone = "blue" | "aqua" | "violet" | "serious" | "critical" | "ghost";

/** One stored event, reduced to what the event view draws and filters by. */
export interface AppEvent {
  readonly id: string;
  readonly atMs: number;
  readonly operation: string;
  readonly failed: boolean;
  readonly result: string;
  readonly tone: ResultTone;
  readonly ms: number;
  readonly work: Readonly<Record<string, number>>;
  readonly release: string;
  readonly message: string | undefined;
}

export interface ResultShare {
  readonly result: string;
  readonly tone: ResultTone;
  readonly count: number;
}

/** Drawing and reading order: work that succeeded first, failures last and on top. */
export const RESULT_TONES: readonly ResultTone[] = ["blue", "aqua", "ghost", "violet", "serious", "critical"];

function resultOf(event: ExternalEvent): Pick<AppEvent, "result" | "tone"> {
  const { http_status: status, exit_code: exit } = event.work;
  const code = event.error?.code;
  if (status !== undefined) return { result: String(status), tone: status >= 500 ? "critical" : status >= 400 ? "violet" : status >= 300 ? "aqua" : "blue" };
  if (code === "exit.memory_limit") return { result: "out of memory", tone: "critical" };
  if (code === "admission.refused") return { result: "refused", tone: "critical" };
  if (code === "exit.unrecorded") return { result: "exit unknown", tone: "ghost" };
  if (exit !== undefined) return { result: `exit ${exit}`, tone: exit === 0 ? "blue" : "serious" };
  if (event.outcome === "ok") return { result: "ok", tone: "blue" };
  return { result: code ?? event.outcome, tone: event.outcome === "cancelled" ? "ghost" : "critical" };
}

/** An HTTP request fails with a 5xx, as in the summary; other work fails unless it succeeded or was cancelled. */
export function toAppEvent({ event }: ExternalEventRecord): AppEvent {
  const status = event.work["http_status"];
  return {
    id: event.eventId, atMs: event.atMs, operation: event.operation, ...resultOf(event),
    failed: status === undefined ? event.outcome !== "ok" && event.outcome !== "cancelled" : status >= 500,
    ms: event.durationMs, work: event.work, release: event.release, message: event.diagnostics?.message
  };
}

const PAGE = 5000;
const MAX_PAGES = 6;

type ReadPage = (window: { readonly fromMs: number; readonly toMs: number; readonly limit: number }) => Promise<readonly ExternalEventRecord[]>;

/** Where to start reading so that the newest events fit, judged from the counts in the summary. */
export function newestWindowStart(summary: Pick<ApplicationSummary, "fromMs" | "buckets">, capacity: number): number {
  const newestFirst = [...summary.buckets].sort((left, right) => right.atMs - left.atMs);
  let start = newestFirst[0]?.atMs ?? summary.fromMs;
  let events = 0;
  for (const bucket of newestFirst) {
    events += bucket.events;
    if (events > capacity) return start;
    start = bucket.atMs;
  }
  return summary.fromMs;
}

/** The endpoint answers oldest first, so a full page is continued from its last event. */
export async function loadEvents(summary: Pick<ApplicationSummary, "fromMs" | "toMs" | "buckets">, read: ReadPage): Promise<readonly AppEvent[]> {
  const found = new Map<string, AppEvent>();
  let fromMs = newestWindowStart(summary, PAGE * MAX_PAGES);
  for (let page = 0; page < MAX_PAGES; page += 1) {
    const records = await read({ fromMs, toMs: summary.toMs, limit: PAGE });
    for (const record of records) found.set(record.event.eventId, toAppEvent(record));
    const last = records.at(-1)?.event.atMs;
    if (records.length < PAGE || last === undefined || last <= fromMs) break;
    fromMs = last;
  }
  return [...found.values()].sort((left, right) => left.atMs - right.atMs);
}

export function resultShares(events: readonly AppEvent[]): readonly ResultShare[] {
  const found = new Map<string, ResultShare>();
  for (const { result, tone } of events) found.set(result, { result, tone, count: (found.get(result)?.count ?? 0) + 1 });
  return [...found.values()].sort((left, right) => RESULT_TONES.indexOf(left.tone) - RESULT_TONES.indexOf(right.tone) || right.count - left.count);
}

/** The value below which `share` of the ascending values lie. */
export function quantile(sorted: readonly number[], share: number): number | undefined {
  return sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * share))];
}
