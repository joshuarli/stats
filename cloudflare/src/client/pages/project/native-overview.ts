import type { ApplicationSummary, ApplicationTotals } from "../../../observe/application/telemetry.ts";
import { applicationTrack } from "./native-series.ts";

export function operationLabel(operation: string): string {
  const match = /^http\.([a-z]+)\.(.+)$/u.exec(operation);
  if (match !== null) return `${match[1]!.toUpperCase()} ${match[2]!.replaceAll("-", " ")}`;
  return operation.replaceAll(".", " ").replaceAll("_", " ");
}

export function applicationOverview(data: ApplicationSummary) {
  const totals = data.totals;
  const http = (totals?.requests ?? 0) > 0;
  const events = totals?.events ?? 0;
  const failed = (totals?.failed ?? 0) - (totals?.cancelled ?? 0);
  if (failed < 0) throw new RangeError("cancellations exceed unsuccessful events");
  const count = http ? totals!.requests : events;
  const duration = (bucket: ApplicationTotals) => http ? bucket.requestDurationMsSum : bucket.durationMsSum;
  const measured = (bucket: ApplicationTotals) => http ? bucket.requests : bucket.events;
  const traffic = applicationTrack(data, bucket => measured(bucket) * 60_000 / Math.min(data.stepMs, data.toMs - bucket.atMs));
  const failures = applicationTrack(data, bucket => http ? bucket.requests === 0 ? null : bucket.status5xx : bucket.failed - bucket.cancelled);
  const mean = applicationTrack(data, bucket => measured(bucket) === 0 ? null : duration(bucket) / measured(bucket));
  return {
    http, events, count,
    failures: http ? totals?.status5xx ?? 0 : failed,
    meanMs: totals === null || count === 0 ? null : duration(totals) / count,
    maxMs: totals === null || count === 0 ? null : http ? totals.requestDurationMsMax : totals.durationMsMax,
    traffic, failureTrack: failures, mean
  };
}
