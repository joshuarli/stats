import { isFreshnessState, type FreshnessState } from "../../limits.ts";
import { defineCommand } from "../registry.ts";
import { transportError, usageError, EXIT } from "../exit.ts";
import { table, timeText } from "../text.ts";
import { parseDuration } from "../verify/files.ts";

interface ReportingHost {
  readonly name: string;
  readonly revoked: boolean;
  readonly lastReceivedAtMs: number | null;
  /** The server's own judgement of a host registered with a collection profile; null for a host without one and from an older server. */
  readonly registered: RegisteredCadence | null;
}

interface RegisteredCadence {
  readonly state: FreshnessState;
  readonly staleAfterMs: number;
  readonly sampleIntervalMs: number;
  readonly observedSampleIntervalMs: number | null;
}

interface HostReport {
  readonly name: string;
  readonly state: FreshnessState | "missing" | "ambiguous" | "revoked";
  readonly lastReceivedAtMs: number | null;
  /** Present when the host was judged by its registered upload interval instead of the command's maximum age. */
  readonly maxAgeMs?: number;
}

interface CheckHostsPayload {
  readonly maxAgeMs: number;
  readonly hosts: readonly HostReport[];
}

const DEFAULT_MAX_AGE = "2m";
const isInterval = (value: unknown): value is number => typeof value === "number" && Number.isSafeInteger(value) && value > 0;

function decodeRegistered(entry: Readonly<Record<string, unknown>>): RegisteredCadence | null {
  if (entry["freshness"] === undefined) return null;
  const freshness = entry["freshness"] as { state?: unknown; staleAfterMs?: unknown } | null;
  const sampleIntervalMs = (entry["collection"] as { sampleIntervalMs?: unknown } | null | undefined)?.sampleIntervalMs;
  const observed = entry["observedSampleIntervalMs"] ?? null;
  if (!isFreshnessState(freshness?.state) || !isInterval(freshness.staleAfterMs) || !isInterval(sampleIntervalMs) || (observed !== null && !isInterval(observed))) throw new Error("invalid host freshness");
  return { state: freshness.state, staleAfterMs: freshness.staleAfterMs, sampleIntervalMs, observedSampleIntervalMs: observed };
}

function decodeReportingHosts(value: unknown): readonly ReportingHost[] {
  const hosts = (value as { hosts?: unknown } | null)?.hosts;
  if (!Array.isArray(hosts)) throw new Error("expected a hosts array");
  return hosts.map((item: unknown) => {
    const entry = item as Partial<ReportingHost> | null;
    if (typeof entry?.name !== "string" || typeof entry.revoked !== "boolean") throw new Error("invalid host identity");
    const { lastReceivedAtMs } = entry;
    if (lastReceivedAtMs !== null && (typeof lastReceivedAtMs !== "number" || lastReceivedAtMs < 0 ||
      !Number.isSafeInteger(lastReceivedAtMs) || !Number.isFinite(new Date(lastReceivedAtMs).getTime()))) {
      throw new Error("invalid host reporting data");
    }
    return { name: entry.name, revoked: entry.revoked, lastReceivedAtMs, registered: decodeRegistered(item as Readonly<Record<string, unknown>>) };
  });
}

/** `maxAgeMs` null judges a host with a registered collection profile by the server's freshness state, and any other host by the default age. */
function hostReport(name: string, hosts: readonly ReportingHost[], maxAgeMs: number | null, now: number): HostReport {
  const matches = hosts.filter(host => host.name === name);
  const entry = matches[0];
  if (entry === undefined) return { name, state: "missing", lastReceivedAtMs: null };
  if (matches.length !== 1) return { name, state: "ambiguous", lastReceivedAtMs: null };
  const { lastReceivedAtMs } = entry;
  if (entry.revoked) return { name, state: "revoked", lastReceivedAtMs };
  if (maxAgeMs === null && entry.registered !== null) return { name, state: entry.registered.state, lastReceivedAtMs, maxAgeMs: entry.registered.staleAfterMs };
  const cutoff = now - (maxAgeMs ?? parseDuration(DEFAULT_MAX_AGE));
  const reporting = lastReceivedAtMs !== null && lastReceivedAtMs > cutoff && lastReceivedAtMs <= now;
  return { name, state: reporting ? "reporting" : "stale", lastReceivedAtMs };
}

/** Registered settings decide freshness, so an agent that samples at another pace is reported instead of silently judged by the wrong interval. */
function cadenceWarnings(names: readonly string[], hosts: readonly ReportingHost[]): { code: string; message: string }[] {
  return hosts.flatMap(({ name, registered }) => {
    if (!names.includes(name) || registered === null || registered.observedSampleIntervalMs === null) return [];
    const { sampleIntervalMs, observedSampleIntervalMs } = registered;
    const ratio = observedSampleIntervalMs / sampleIntervalMs;
    return ratio > 1.5 || ratio < 1 / 1.5
      ? [{ code: "cadence_mismatch", message: `${name} is registered to sample every ${sampleIntervalMs / 1000}s but samples about every ${Math.round(observedSampleIntervalMs / 1000)}s; make its agent configuration and its registration agree` }]
      : [];
  });
}

export const checkHostsCommand = defineCommand<CheckHostsPayload>({
  name: "check hosts",
  summary: "verify that each expected host recently delivered telemetry",
  description: [
    "Reads the installation's host roster and checks each exact name against the server receipt time.",
    "A host registered with a collection profile is judged by the server from its own upload interval; any other host by a maximum age of 2m. An explicit --max-age applies to every host.",
    "Exit 7 if an expected host is missing, ambiguous, revoked, stale, offline, awaiting its first observation, or unknown. A snapshot can return 200 and still fail the freshness check."
  ],
  access: "read",
  targets: ["orange", "node"],
  options: {
    hosts: { type: "string", placeholder: "NAMES", required: true, description: "comma-separated names of expected online hosts" },
    "max-age": { type: "string", placeholder: "SPAN", description: "maximum age of the latest host receipt, for every host (default: 2m, or the registered interval of a host with a collection profile)" }
  },
  examples: ["statsctl check hosts --hosts threadripper --json", "statsctl check hosts --hosts threadripper --max-age 2m --json"],
  limitations: ["Run after at least one reporting interval to verify recovery. A fresh receipt alone does not verify complete backfill."],
  async run(context) {
    const names = (context.option("hosts") ?? "").split(",").map(name => name.trim());
    if (names.includes("") || new Set(names).size !== names.length) throw usageError("--hosts must list distinct, nonempty names");
    const maxAge = context.option("max-age");
    const explicitMs = maxAge === undefined ? null : parseDuration(maxAge);
    const response = await context.http.getJson("/api/v1/hosts", decodeReportingHosts);
    if (response.kind !== "ok") throw transportError("contract", "host list answered not-modified to an unconditional request");
    const now = context.now();
    const hosts = names.map(name => hostReport(name, response.value, explicitMs, now));
    const warnings = cadenceWarnings(names, response.value);
    return { payload: { maxAgeMs: explicitMs ?? parseDuration(DEFAULT_MAX_AGE), hosts }, ...(warnings.length === 0 ? {} : { warnings }), exit: hosts.every(host => host.state === "reporting") ? EXIT.ok : EXIT.regressed };
  },
  render(payload) {
    return table(payload.hosts.map(item => [item.name, item.state, timeText(item.lastReceivedAtMs)]));
  }
});
