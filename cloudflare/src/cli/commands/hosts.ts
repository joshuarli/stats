import type { HostRetirement } from "../../core/installation/host-retirement.ts";
import { HOST_ID } from "../../core/installation/services.ts";
import { isFreshnessState, type FreshnessState } from "../../limits.ts";
import { transportError, usageError, EXIT } from "../exit.ts";
import { defineCommand, type CommandContext } from "../registry.ts";
import { table, timeText } from "../text.ts";
import { parseDuration } from "../verify/files.ts";

interface ListedHost {
  readonly hostId: string;
  readonly name: string;
  /** For a host without a collection profile this follows the server's 45-second rule: reporting or stale. */
  readonly state: FreshnessState | "revoked" | "retired";
  readonly createdAtMs: number;
  readonly lastReceivedAtMs: number | null;
  readonly retired?: HostRetirement;
}

interface HostsPayload {
  readonly hosts: readonly ListedHost[];
  /** Hosts that this list leaves out because they are retired; null in a list of retired hosts. */
  readonly retiredHosts: number | null;
  /** Pass as --before for the next page; null when nothing was cut. */
  readonly next: string | null;
}

interface RetiredPage {
  readonly hosts: readonly ListedHost[];
  readonly next: string | null;
}

const isTime = (value: unknown): value is number => typeof value === "number" && Number.isSafeInteger(value) && value >= 0;

function decodeHost(value: unknown): ListedHost {
  const { hostId, name, createdAtMs, lastReceivedAtMs, revoked, online, freshness, retired } = (value ?? {}) as Readonly<Record<string, unknown>>;
  if (typeof hostId !== "string" || !HOST_ID.test(hostId) || typeof name !== "string") throw new Error("invalid host identity");
  if (!isTime(createdAtMs) || (lastReceivedAtMs !== null && !isTime(lastReceivedAtMs)) || typeof revoked !== "boolean" || typeof online !== "boolean") throw new Error("invalid host state");
  const identity = { hostId, name, createdAtMs, lastReceivedAtMs };
  if (retired !== undefined) {
    const { atMs, reason } = (retired ?? {}) as Readonly<Record<string, unknown>>;
    if (!isTime(atMs) || typeof reason !== "string") throw new Error("invalid host retirement");
    return { ...identity, state: "retired", retired: { atMs, reason } };
  }
  if (revoked) return { ...identity, state: "revoked" };
  const judged = (freshness as { state?: unknown } | undefined)?.state;
  if (judged !== undefined && !isFreshnessState(judged)) throw new Error("invalid host freshness");
  return { ...identity, state: judged ?? (online ? "reporting" : lastReceivedAtMs === null ? "awaiting-first-observation" : "stale") };
}

function decodeHosts(value: unknown): ListedHost[] {
  const hosts = (value as { hosts?: unknown } | null)?.hosts;
  if (!Array.isArray(hosts)) throw new Error("expected a hosts array");
  return hosts.map(decodeHost);
}

function decodeLive(value: unknown): { hosts: ListedHost[]; retiredHosts: number } {
  const retiredHosts = (value as { retiredHosts?: unknown } | null)?.retiredHosts ?? 0;
  if (!isTime(retiredHosts)) throw new Error("invalid retired host count");
  return { hosts: decodeHosts(value), retiredHosts };
}

function decodeRetired(value: unknown): RetiredPage {
  const next = (value as { next?: unknown } | null)?.next;
  if (next !== null && typeof next !== "string") throw new Error("invalid next page");
  return { hosts: decodeHosts(value), next };
}

async function read<T>(context: CommandContext, path: string, decode: (value: unknown) => T): Promise<T> {
  const response = await context.http.getJson(path, decode);
  if (response.kind !== "ok") throw transportError("contract", "host list answered not-modified to an unconditional request");
  return response.value;
}

/** One page of retired hosts, newest retirement first. */
function readRetiredHosts(context: CommandContext, query: { readonly name?: string | undefined; readonly limit?: number | undefined; readonly before?: string | undefined }): Promise<RetiredPage> {
  const params = new URLSearchParams();
  for (const [key, value] of Object.entries(query)) if (value !== undefined) params.set(key, String(value));
  return read(context, `/api/v1/hosts/retired?${params}`, decodeRetired);
}

export const hostsCommand = defineCommand<HostsPayload>({
  name: "hosts",
  summary: "list registered hosts with their ids and states, or the retired ones",
  description: [
    "Lists every host that is not retired: id, name, state by the server's rules, and the last receipt. Names can repeat; the id is the identity.",
    "With --retired it lists retired hosts instead, newest retirement first, with the time and reason. A retired host's history stays readable by its id until it expires."
  ],
  access: "read",
  targets: ["orange", "node"],
  options: {
    name: { type: "string", placeholder: "NAME", description: "only hosts with exactly this name" },
    retired: { type: "boolean", description: "list retired hosts instead of live ones" },
    limit: { type: "string", placeholder: "N", description: "with --retired, hosts per page from 1 to 500 (default: 100)" },
    before: { type: "string", placeholder: "CURSOR", description: "with --retired, payload.next of the previous page" }
  },
  examples: ["statsctl hosts --json", "statsctl hosts --retired --name build-worker --json"],
  limitations: ["A retired page may be cut: read payload.next before counting hosts."],
  async run(context) {
    const name = context.option("name");
    const limit = context.option("limit");
    const before = context.option("before");
    if (context.flag("retired")) {
      if (limit !== undefined && (!/^\d{1,3}$/u.test(limit) || Number(limit) < 1 || Number(limit) > 500)) throw usageError("--limit must be from 1 to 500");
      return { payload: { ...await readRetiredHosts(context, { name, limit: limit === undefined ? undefined : Number(limit), before }), retiredHosts: null } };
    }
    if (limit !== undefined || before !== undefined) throw usageError("--limit and --before need --retired");
    const { hosts, retiredHosts } = await read(context, "/api/v1/hosts", decodeLive);
    return { payload: { hosts: name === undefined ? hosts : hosts.filter(host => host.name === name), retiredHosts, next: null } };
  },
  render({ hosts, retiredHosts, next }) {
    return [
      ...table([["host", "name", "state", "last receipt", "retired"], ...hosts.map(host => [host.hostId, host.name, host.state, timeText(host.lastReceivedAtMs), host.retired === undefined ? "-" : `${timeText(host.retired.atMs)} ${host.retired.reason}`])]),
      ...(retiredHosts === null || retiredHosts === 0 ? [] : [`${retiredHosts} retired, not listed; see --retired`]),
      ...(next === null ? [] : [`more: --before ${next}`])
    ];
  }
});

export const hostRetireCommand = defineCommand<ListedHost>({
  name: "host retire",
  summary: "record that a host is gone for good and disable its token",
  description: [
    "MUTATION: retires one host through POST /api/v1/admin/hosts/ID/retire. Its token stops working at once, it leaves the host list, and nothing expects it to report again.",
    "Its history stays readable by id and expires by the ordinary retention. Repeating the command is safe and answers the first time and reason."
  ],
  access: "mutation",
  targets: ["orange", "node"],
  options: {
    host: { type: "string", placeholder: "ID", required: true, description: "host id from `statsctl hosts`; a name is refused because names repeat" },
    reason: { type: "string", placeholder: "TEXT", required: true, description: "why it is gone, 1-200 printable characters" }
  },
  examples: ["statsctl host retire --host h_0123456789abcdef0123456789abcdef --reason 'worker destroyed after its job'"],
  limitations: ["There is no undo: a returning machine needs a new registration.", "Uploads still queued on the host are refused afterwards, so retire it after its last upload."],
  async run(context) {
    const hostId = context.option("host") ?? "";
    if (!HOST_ID.test(hostId)) throw usageError("--host must be a host id, h_ and 32 hex digits");
    const reason = (context.option("reason") ?? "").trim();
    if (reason === "") throw usageError("--reason must not be empty");
    const host = await context.http.postJson(`/api/v1/admin/hosts/${hostId}/retire`, { reason }, decodeHost);
    if (host.hostId !== hostId || host.state !== "retired") throw transportError("contract", "the server did not confirm the retirement");
    return { payload: host };
  },
  render: host => [`retired ${host.name} (${host.hostId}) at ${timeText(host.retired?.atMs ?? null)}: ${host.retired?.reason ?? ""}`]
});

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
  readonly state: FreshnessState | "missing" | "ambiguous" | "revoked" | "retired";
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

interface Roster {
  readonly hosts: readonly ReportingHost[];
  /** How many retired hosts the server left out; 0 from a server without retirement. */
  readonly retiredHosts: number;
}

function decodeRoster(value: unknown): Roster {
  const { hosts, retiredHosts = 0 } = (value ?? {}) as { hosts?: unknown; retiredHosts?: unknown };
  if (!Array.isArray(hosts)) throw new Error("expected a hosts array");
  if (typeof retiredHosts !== "number" || !Number.isSafeInteger(retiredHosts) || retiredHosts < 0) throw new Error("invalid retired host count");
  return { retiredHosts, hosts: hosts.map((item: unknown) => {
    const entry = item as Partial<ReportingHost> | null;
    if (typeof entry?.name !== "string" || typeof entry.revoked !== "boolean") throw new Error("invalid host identity");
    const { lastReceivedAtMs } = entry;
    if (lastReceivedAtMs !== null && (typeof lastReceivedAtMs !== "number" || lastReceivedAtMs < 0 ||
      !Number.isSafeInteger(lastReceivedAtMs) || !Number.isFinite(new Date(lastReceivedAtMs).getTime()))) {
      throw new Error("invalid host reporting data");
    }
    return { name: entry.name, revoked: entry.revoked, lastReceivedAtMs, registered: decodeRegistered(item as Readonly<Record<string, unknown>>) };
  }) };
}

/** Names the live roster lacks may belong to retired hosts, which is a recorded decision and not a lost host. */
async function namedRetired(context: CommandContext, name: string): Promise<HostReport | null> {
  const { hosts: [newest] } = await readRetiredHosts(context, { name, limit: 1 });
  return newest === undefined ? null : { name, state: "retired", lastReceivedAtMs: newest.lastReceivedAtMs };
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
    "Exit 7 if an expected host is missing, ambiguous, revoked, retired, stale, offline, awaiting its first observation, or unknown. A name shared by a retired and a live host means the live one. A snapshot can return 200 and still fail the freshness check."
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
    const response = await context.http.getJson("/api/v1/hosts", decodeRoster);
    if (response.kind !== "ok") throw transportError("contract", "host list answered not-modified to an unconditional request");
    const now = context.now();
    const roster = response.value;
    const hosts = await Promise.all(names.map(async name => {
      const report = hostReport(name, roster.hosts, explicitMs, now);
      return (report.state === "missing" && roster.retiredHosts > 0 ? await namedRetired(context, name) : null) ?? report;
    }));
    const warnings = cadenceWarnings(names, roster.hosts);
    return { payload: { maxAgeMs: explicitMs ?? parseDuration(DEFAULT_MAX_AGE), hosts }, ...(warnings.length === 0 ? {} : { warnings }), exit: hosts.every(host => host.state === "reporting") ? EXIT.ok : EXIT.regressed };
  },
  render(payload) {
    return table(payload.hosts.map(item => [item.name, item.state, timeText(item.lastReceivedAtMs)]));
  }
});
