import type { HostRetirement } from "../../core/installation/host-retirement.ts";
import type { HostUsage, UsageLevel, UsageResource } from "../../core/installation/host-usage-model.ts";
import { HOST_ID } from "../../core/installation/services.ts";
import { isFreshnessState, RANGE_MS, RANGES, type FreshnessState } from "../../limits.ts";
import type { Unknowable, ValueKind, Warning } from "../envelope.ts";
import { CommandError, transportError, usageError, EXIT } from "../exit.ts";
import { defineCommand, type CommandContext } from "../registry.ts";
import { cannotKnowText, table, timeText } from "../text.ts";

const DURATION = /^([1-9][0-9]{0,5})(s|m|h|d)$/u;
const UNIT_MS = { s: 1000, m: 60_000, h: 3_600_000, d: 86_400_000 } as const;
const MAX_AGE_LIMIT_MS = 7 * 86_400_000;

function parseDuration(value: string): number {
  const match = DURATION.exec(value);
  if (match === null) throw usageError("--max-age must be a number of seconds, minutes, hours, or days such as 90s, 30m, 2h, or 1d");
  const ms = Number(match[1]) * UNIT_MS[match[2] as keyof typeof UNIT_MS];
  if (ms > MAX_AGE_LIMIT_MS) throw usageError("--max-age must be at most 7d");
  return ms;
}

export interface ListedHost {
  readonly hostId: string;
  readonly name: string;
  /** For a host without a collection profile this follows the server's 45-second rule: reporting or stale. */
  readonly state: FreshnessState | "revoked" | "retired";
  readonly createdAtMs: number;
  readonly lastReceivedAtMs: number | null;
  readonly profile: HostProfile;
  readonly retired?: HostRetirement;
}

interface HostProfile {
  readonly name: string;
  /** `default` is a host registered without a profile: the server treats it as persistent and judges it by its 45-second rule, so no interval is registered. */
  readonly source: "registered" | "default";
  readonly sampleIntervalMs: number | null;
  readonly uploadIntervalMs: number | null;
}

/** Why a resource may have limited the work on a host, by CONSTRAINT_RULE. */
interface Constraint {
  readonly resource: UsageResource;
  readonly measure: "mean" | "peak";
  readonly value: number;
  readonly threshold: number;
}

type HostUse = Omit<HostUsage, "hostId"> & { readonly coverage: number | null; readonly constraints: readonly Constraint[] };

interface HostsPayload {
  readonly source: "host-telemetry";
  readonly population: string;
  readonly states: Readonly<Record<string, number>>;
  readonly hosts: readonly (ListedHost & { readonly use?: HostUse | null })[];
  /** Present with --window. */
  readonly window?: { readonly span: string; readonly fromMs: number; readonly toMs: number };
  readonly constraintRule?: typeof CONSTRAINT_RULE;
  readonly values: Readonly<Record<string, ValueKind>>;
  readonly cannotKnow: readonly Unknowable[];
  /** Hosts that this list leaves out because they are retired; null in a list of retired hosts. */
  readonly retiredHosts: number | null;
  /** Pass as --before for the next page; null when nothing was cut. */
  readonly next: string | null;
}

interface RetiredPage {
  readonly hosts: readonly ListedHost[];
  readonly next: string | null;
}

/** A host is called constrained by a resource whose level reaches one of these percentages. The link speed is unknown, so the network is never judged. */
const CONSTRAINT_RULE = {
  cpuUsedPct: { mean: 80 }, cpuStealPct: { mean: 10 }, cpuWaitingPct: { mean: 25 }, memoryUsedPct: { peak: 90 }, memoryWaitingPct: { mean: 10 }, ioWaitingPct: { mean: 25 }, disk: { mean: 80 }, filesystem: { peak: 90 }
} as const satisfies Partial<Record<UsageResource, { readonly mean: number } | { readonly peak: number }>>;
const MAX_USE_HOSTS = 50;

const isTime = (value: unknown): value is number => typeof value === "number" && Number.isSafeInteger(value) && value >= 0;

function decodeProfile(value: unknown): HostProfile {
  if (value === undefined) return { name: "persistent", source: "default", sampleIntervalMs: null, uploadIntervalMs: null };
  const { profile, sampleIntervalMs, uploadIntervalMs } = (value ?? {}) as Readonly<Record<string, unknown>>;
  if (typeof profile !== "string" || !isTime(sampleIntervalMs) || !isTime(uploadIntervalMs)) throw new Error("invalid host collection profile");
  return { name: profile, source: "registered", sampleIntervalMs, uploadIntervalMs };
}

export function decodeHost(value: unknown): ListedHost {
  const { hostId, name, createdAtMs, lastReceivedAtMs, revoked, online, freshness, retired, collection } = (value ?? {}) as Readonly<Record<string, unknown>>;
  if (typeof hostId !== "string" || !HOST_ID.test(hostId) || typeof name !== "string") throw new Error("invalid host identity");
  if (!isTime(createdAtMs) || (lastReceivedAtMs !== null && !isTime(lastReceivedAtMs)) || typeof revoked !== "boolean" || typeof online !== "boolean") throw new Error("invalid host state");
  const identity = { hostId, name, createdAtMs, lastReceivedAtMs, profile: decodeProfile(collection) };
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

const isLevel = (value: unknown): value is UsageLevel => typeof value === "object" && value !== null && ["mean", "peak"].every(key => Number.isFinite((value as Record<string, unknown>)[key]));

function decodeUsage(value: unknown): HostUsage {
  const usage = (value ?? {}) as Readonly<Record<string, unknown>>;
  const { hostId, fromMs, toMs, bucketMs, buckets, coveredMs, expectedMs, unavailable } = usage;
  if (typeof hostId !== "string" || ![fromMs, toMs, bucketMs, buckets, coveredMs, expectedMs].every(isTime) || !Array.isArray(unavailable)) throw new Error("invalid host usage");
  for (const key of ["cpuUsedPct", "cpuStealPct", "cpuWaitingPct", "memoryUsedPct", "memoryWaitingPct", "ioWaitingPct"]) if (usage[key] !== null && !isLevel(usage[key])) throw new Error(`invalid ${key}`);
  for (const [key, levels] of [["disk", ["busyPct", "bytesPerSec"]], ["filesystem", ["usedPct"]], ["network", ["bytesPerSec", "faultsPerSec"]]] as const) {
    const device = usage[key] as Readonly<Record<string, unknown>> | null | undefined;
    if (device !== null && (typeof device?.["id"] !== "string" || !levels.every(name => isLevel(device[name])))) throw new Error(`invalid ${key} usage`);
  }
  return value as HostUsage;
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

function usedLevel(usage: HostUsage, resource: UsageResource): UsageLevel | null {
  if (resource === "disk") return usage.disk?.busyPct ?? null;
  if (resource === "filesystem") return usage.filesystem?.usedPct ?? null;
  return resource === "network" ? null : usage[resource];
}

function constraintsOf(usage: HostUsage): Constraint[] {
  return (Object.entries(CONSTRAINT_RULE) as [UsageResource, { readonly mean?: number; readonly peak?: number }][]).flatMap(([resource, rule]) => {
    const measure = rule.mean === undefined ? "peak" : "mean";
    const threshold = rule[measure]!;
    const value = usedLevel(usage, resource)?.[measure];
    return value === undefined || value < threshold ? [] : [{ resource, measure, value, threshold }];
  });
}

async function readUse(context: CommandContext, hostId: string, fromMs: number, toMs: number): Promise<HostUse> {
  const { hostId: described, ...usage } = await read(context, `/api/v1/hosts/${hostId}/usage?fromMs=${fromMs}&toMs=${toMs}`, decodeUsage);
  if (described !== hostId) throw transportError("contract", `the usage of host ${hostId} described ${described}`);
  return { ...usage, coverage: usage.expectedMs === 0 ? null : Math.min(1, usage.coveredMs / usage.expectedMs), constraints: constraintsOf({ hostId, ...usage }) };
}

/** Live and retired hosts by id; an id the server does not know is left out. */
export async function readHostsById(context: CommandContext, hostIds: readonly string[]): Promise<ReadonlyMap<string, ListedHost>> {
  const known = new Map((await read(context, "/api/v1/hosts", decodeLive)).hosts.map(host => [host.hostId, host]));
  const found = await Promise.all(hostIds.map(async hostId => known.get(hostId) ?? await read(context, `/api/v1/hosts/${hostId}`, decodeHost).catch((error: unknown) => {
    if (error instanceof CommandError && error.code === "not_found") return null;
    throw error;
  })));
  return new Map(found.flatMap(host => host === null ? [] : [[host.hostId, host]]));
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

const HOST_LIMITS: readonly Unknowable[] = [
  { question: "whether a host would accept another workload now", because: "Stats receives telemetry and does not schedule; reporting means only that the host sends samples" },
  { question: "machines that were never registered", because: "a machine without a registration sends nothing that Stats could miss" }
];
const USE_LIMITS: readonly Unknowable[] = [
  { question: "how much of this a workload used", because: "these levels belong to the whole machine; beside a workload they are correlated with the machine, never the workload's own use" },
  { question: "whether the network was the bottleneck", because: "Stats does not know the speed of the link, so only the bytes and the dropped or faulty packets are shown" }
];

const percent = (level: UsageLevel | null | undefined): string => level === null || level === undefined ? "-" : `${level.mean.toFixed(0)}/${level.peak.toFixed(0)}%`;
const rate = (level: UsageLevel | undefined): string => level === undefined ? "-" : `${(level.mean / 1000).toFixed(1)}/${(level.peak / 1000).toFixed(1)} kB/s`;

function useRows(hosts: HostsPayload["hosts"]): string[][] {
  return [["host", "name", "state", "covered", "cpu", "cpu wait", "memory", "io wait", "disk busy", "filesystem", "network", "constrained by"], ...hosts.map(({ hostId, name, state, use }) => [
    hostId, name, state,
    ...(use === null || use === undefined ? ["not read"] : use.buckets === 0 ? ["no samples"] : [
      use.coverage === null ? "-" : `${Math.floor(use.coverage * 100)}%`, percent(use.cpuUsedPct), percent(use.cpuWaitingPct), percent(use.memoryUsedPct), percent(use.ioWaitingPct), percent(use.disk?.busyPct), percent(use.filesystem?.usedPct), rate(use.network?.bytesPerSec),
      use.constraints.length === 0 ? "nothing measured" : use.constraints.map(({ resource }) => resource).join(", ")
    ])
  ])];
}

/** The hosts retired since `fromMs`, which were capacity for a part of the window. */
async function retiredSince(context: CommandContext, name: string | undefined, fromMs: number): Promise<{ readonly hosts: readonly ListedHost[]; readonly cut: boolean }> {
  const { hosts, next } = await readRetiredHosts(context, { name });
  const recent = hosts.filter(host => host.retired!.atMs > fromMs);
  return { hosts: recent, cut: next !== null && recent.length === hosts.length };
}

export const hostsCommand = defineCommand<HostsPayload>({
  name: "hosts",
  summary: "list registered hosts with their states, profiles and use, or the retired ones",
  description: [
    "Lists every host that is not retired: id, name, state by the server's rules, collection profile, and the last receipt. Names can repeat; the id is the identity. A host in any state but reporting is missing telemetry.",
    "With --window it adds what each machine did: CPU, memory, disk, filesystem and network levels as mean and peak over every stored rollup, how much of the window samples cover, and which levels reached constraintRule. Hosts retired within the window are included, because they were capacity for part of it.",
    "With --retired it lists retired hosts instead, newest retirement first, with the time and reason. A retired host's history stays readable by its id until it expires."
  ],
  access: "read",
  options: {
    name: { type: "string", placeholder: "NAME", description: "only hosts with exactly this name" },
    window: { type: "string", placeholder: "SPAN", description: `add each machine's use over a trailing window, one of ${RANGES.join(", ")}` },
    retired: { type: "boolean", description: "list retired hosts instead of live ones" },
    limit: { type: "string", placeholder: "N", description: "with --retired, hosts per page from 1 to 500 (default: 100)" },
    before: { type: "string", placeholder: "CURSOR", description: "with --retired, payload.next of the previous page" }
  },
  exclusive: [["window", "retired"]],
  examples: ["statsctl hosts --json", "statsctl hosts --window 24h --json", "statsctl hosts --retired --name build-worker --json"],
  limitations: [
    "A retired page may be cut: read payload.next before counting hosts.",
    "Levels belong to the machine, never to one workload. A level that was not sampled is null and named in use.unavailable; it is not zero.",
    "A peak is the highest mean of one bucket: a minute for windows up to 24h, an hour for longer ones. A shorter burst is flattened.",
    `--window reads the use of at most ${MAX_USE_HOSTS} hosts; the others have use null and a warning says so.`
  ],
  async run(context) {
    const name = context.option("name");
    const limit = context.option("limit");
    const before = context.option("before");
    const span = context.option("window");
    const values: Record<string, ValueKind> = { state: "inferred", lastReceivedAtMs: "measured", profile: "registered", release: "unavailable" };
    const describe = (hosts: readonly ListedHost[]): Pick<HostsPayload, "source" | "states" | "values" | "cannotKnow"> => ({
      source: "host-telemetry", states: Object.fromEntries([...new Set(hosts.map(host => host.state))].sort().map(state => [state, hosts.filter(host => host.state === state).length])), values, cannotKnow: HOST_LIMITS
    });
    if (context.flag("retired")) {
      if (limit !== undefined && (!/^\d{1,3}$/u.test(limit) || Number(limit) < 1 || Number(limit) > 500)) throw usageError("--limit must be from 1 to 500");
      const page = await readRetiredHosts(context, { name, limit: limit === undefined ? undefined : Number(limit), before });
      return { payload: { ...describe(page.hosts), population: "one page of retired hosts", ...page, retiredHosts: null } };
    }
    if (limit !== undefined || before !== undefined) throw usageError("--limit and --before need --retired");
    const range = RANGES.find(candidate => candidate === span);
    if (span !== undefined && range === undefined) throw usageError(`--window must be one of ${RANGES.join(", ")}`);
    const live = await read(context, "/api/v1/hosts", decodeLive);
    const named = name === undefined ? live.hosts : live.hosts.filter(host => host.name === name);
    if (range === undefined) return { payload: { ...describe(named), population: "every registered host that is not retired", hosts: named, retiredHosts: live.retiredHosts, next: null } };

    const toMs = context.now();
    const fromMs = toMs - RANGE_MS[range];
    const retired = live.retiredHosts === 0 ? { hosts: [], cut: false } : await retiredSince(context, name, fromMs);
    const all = [...named, ...retired.hosts];
    const hosts: (ListedHost & { readonly use: HostUse | null })[] = [];
    for (const host of all) hosts.push({ ...host, use: hosts.length < MAX_USE_HOSTS ? await readUse(context, host.hostId, fromMs, toMs) : null });
    const warnings: Warning[] = [
      ...(all.length > MAX_USE_HOSTS ? [{ code: "use_truncated", message: `use was read for ${MAX_USE_HOSTS} of ${all.length} hosts; narrow with --name` }] : []),
      ...(retired.cut ? [{ code: "retired_truncated", message: `more than ${retired.hosts.length} hosts were retired in this window and only the newest are listed; page the rest with --retired` }] : [])
    ];
    const first = hosts.find(host => host.use !== null)?.use;
    return {
      windows: [{ fromMs: first?.fromMs ?? fromMs, toMs: first?.toMs ?? toMs }],
      units: { "*Pct": "percent of the whole machine", bytesPerSec: "bytes per second, read plus written or received plus sent", faultsPerSec: "dropped or faulty packets per second", "*Ms": "milliseconds", coverage: "share of the time the host was registered" },
      ...(warnings.length === 0 ? {} : { warnings }),
      payload: {
        ...describe(all), population: "every registered host that is not retired, and those retired in the window", hosts, retiredHosts: live.retiredHosts - retired.hosts.length, next: null,
        window: { span: range, fromMs: first?.fromMs ?? fromMs, toMs: first?.toMs ?? toMs }, constraintRule: CONSTRAINT_RULE,
        values: { ...values, use: warnings.length === 0 ? "measured" : "truncated", constraints: "inferred", perWorkloadUse: "unavailable" }, cannotKnow: [...HOST_LIMITS, ...USE_LIMITS]
      }
    };
  },
  render({ hosts, window, retiredHosts, next, cannotKnow }) {
    return [
      ...(window === undefined
        ? table([["host", "name", "state", "profile", "last receipt", "retired"], ...hosts.map(host => [host.hostId, host.name, host.state, host.profile.source === "default" ? `${host.profile.name} (default)` : host.profile.name, timeText(host.lastReceivedAtMs), host.retired === undefined ? "-" : `${timeText(host.retired.atMs)} ${host.retired.reason}`])])
        : [`use of each machine, last ${window.span}: [${timeText(window.fromMs)}, ${timeText(window.toMs)}); mean/peak`, ...table(useRows(hosts))]),
      ...(retiredHosts === null || retiredHosts === 0 ? [] : [`${retiredHosts} retired, not listed; see --retired`]),
      ...(next === null ? [] : [`more: --before ${next}`]),
      ...cannotKnowText(cannotKnow)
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
