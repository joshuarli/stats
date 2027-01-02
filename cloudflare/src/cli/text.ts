import type { Unknowable } from "./envelope.ts";
import type { ProducerCoverage } from "../observe/application/producer-coverage.ts";

/** Rows of a listing that text output shows; --json carries all of them. */
export const TEXT_ROWS = 50;

export function timeText(atMs: number | null): string {
  return atMs === null ? "never" : new Date(atMs).toISOString();
}

export function cannotKnowText(limits: readonly Unknowable[]): string[] {
  return limits.map(({ question, because }) => `cannot be known: ${question}, because ${because}`);
}

export function useColour(env: NodeJS.ProcessEnv, isTty: boolean, json: boolean): boolean {
  return isTty && !json && (env["NO_COLOR"] === undefined || env["NO_COLOR"] === "") && env["TERM"] !== "dumb";
}

export function table(rows: readonly (readonly string[])[]): string[] {
  const widths = rows[0]?.map((_, column) => Math.max(...rows.map(row => row[column]?.length ?? 0))) ?? [];
  return rows.map(row => row.map((cell, column) => cell.padEnd(widths[column] ?? 0)).join("  ").trimEnd());
}

export function producerCoverageText({ state, reason, missing }: ProducerCoverage): string {
  if (missing.count === 0) return `${state} (${reason})`;
  return `${state} (${reason}); missing: ${missingProducersText(missing)}`;
}

export function missingProducersText({ producers, unidentified }: ProducerCoverage["missing"]): string {
  const known = producers.map(item => `${item.id} last reported ${timeText(item.lastReportedMs)}`);
  return [...known, ...(unidentified === 0 ? [] : [`${unidentified} not identified by any frame in this read`])].join("; ");
}
