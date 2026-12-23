import { ONLINE_WINDOW_MS } from "../../limits.ts";

export type CgroupState = "reported" | "no_host" | "no_usage_read" | "no_sample" | "stale" | "not_in_window" | "not_applicable" | "unavailable" | "invalid_unit" | "not_listed";

export const CGROUP_LABEL: Readonly<Record<CgroupState, string>> = {
  reported: "reported",
  no_host: "no host assigned",
  no_usage_read: "usage could not be read",
  not_in_window: "no usage in this window",
  not_applicable: "not applicable, host has no cgroups",
  unavailable: "listed but unreadable",
  invalid_unit: "registered unit names no cgroup",
  not_listed: "not listed by the host agent",
  no_sample: "host sample unreadable",
  stale: "host sample is stale"
};

export interface CgroupStatus {
  readonly state: CgroupState;
  readonly detail: string;
}

/** What a host agent's newest sample says about cgroup services: when it arrived, which names it lists and whether it could read a cgroup hierarchy at all. */
export interface HostCgroupReport {
  readonly receivedAtMs: number;
  /** The age past which this sample no longer describes the host; the online window unless the host is registered with a slower cadence. */
  readonly staleAfterMs: number;
  /** When the host was retired; null while it is live. */
  readonly retiredAtMs: number | null;
  readonly noHierarchy: boolean;
  readonly listed: ReadonlyMap<string, "measured" | "unavailable">;
}

const UNIT_NAME = /^[A-Za-z0-9][A-Za-z0-9._@-]{0,127}$/u;

export function decodeHostCgroupReport(value: unknown): HostCgroupReport {
  const receivedAtMs = (value as { receivedAtMs?: unknown } | null)?.receivedAtMs;
  if (typeof receivedAtMs !== "number" || !Number.isFinite(receivedAtMs)) throw new Error("invalid latest host receivedAtMs");
  const staleAfterMs = (value as { staleAfterMs?: unknown }).staleAfterMs ?? ONLINE_WINDOW_MS;
  if (typeof staleAfterMs !== "number" || !Number.isSafeInteger(staleAfterMs) || staleAfterMs <= 0) throw new Error("invalid latest host staleAfterMs");
  const retired = (value as { retired?: { atMs?: unknown } }).retired;
  const retiredAtMs = retired === undefined ? null : retired.atMs;
  if (retiredAtMs !== null && (typeof retiredAtMs !== "number" || !Number.isSafeInteger(retiredAtMs))) throw new Error("invalid latest host retirement");
  const sample = (value as { sample?: unknown } | null)?.sample as { services?: unknown; unavailable?: unknown } | null | undefined;
  if (typeof sample !== "object" || sample === null) throw new Error("invalid latest host sample");
  const listed = new Map<string, "measured" | "unavailable">();
  if (sample.services !== undefined) {
    if (!Array.isArray(sample.services)) throw new Error("invalid latest host services");
    for (const raw of sample.services as unknown[]) {
      const item = raw as { name?: unknown; unavailable?: unknown } | null;
      if (typeof item?.name !== "string") throw new Error("invalid latest host service");
      listed.set(item.name, item.unavailable === true ? "unavailable" : "measured");
    }
  }
  if (sample.unavailable !== undefined && !Array.isArray(sample.unavailable)) throw new Error("invalid latest host unavailable groups");
  return { receivedAtMs, staleAfterMs, retiredAtMs, noHierarchy: (sample.unavailable as unknown[] | undefined)?.includes("services") === true, listed };
}

/** Mirrors the host agent's unit_cgroup in agent/src/cgroup.rs: true when the agent can map the unit to a cgroup path. */
export function unitNamesCgroup(unit: string): boolean {
  if (!UNIT_NAME.test(unit)) return false;
  if (unit.startsWith("openrc.")) return unit.length > "openrc.".length;
  if (unit.endsWith(".scope")) {
    const stem = unit.slice(0, -".scope".length);
    return stem.length > 0 && !stem.includes("@");
  }
  if (unit.endsWith(".slice")) {
    const stem = unit.slice(0, -".slice".length);
    return stem.length > 0 && !stem.startsWith("-") && !stem.endsWith("-") && !stem.includes("--") && !stem.includes("@");
  }
  if (!unit.endsWith(".service")) return false;
  const stem = unit.slice(0, -".service".length);
  if (stem.length === 0) return false;
  const at = stem.indexOf("@");
  return at < 0 || (at > 0 && !stem.includes("@", at + 1));
}

function ageText(ms: number): string {
  const seconds = Math.max(0, Math.round(ms / 1000));
  if (seconds < 120) return `${seconds}s`;
  if (seconds < 7200) return `${Math.round(seconds / 60)}m`;
  if (seconds < 172_800) return `${Math.round(seconds / 3600)}h`;
  return `${Math.round(seconds / 86_400)}d`;
}

/** What is known about the host a service is placed on: null when the service has no host, `report` null when its newest sample could not be read. */
export interface HostCgroupSource {
  readonly report: HostCgroupReport | null;
}

/**
 * Says why a registered service has or lacks cgroup data on one host. The host agent's own services list, not the registered unit,
 * decides what it reports; the unit is display metadata until the agent configuration repeats it. `reported` is null when the
 * service's usage read failed. The newest sample describes the host only while it is recent, so an older one yields no reason.
 */
export function cgroupStatus(input: { readonly service: string; readonly unit: string | null; readonly reported: boolean | null; readonly host: HostCgroupSource | null; readonly nowMs: number }): CgroupStatus {
  const { service, unit, reported, host, nowMs } = input;
  if (reported === true) return { state: "reported", detail: "cgroup usage reported in this window" };
  if (host === null) return { state: "no_host", detail: "the service is not assigned to a host, so no agent reports its cgroup; assign a host and add it to that agent's services" };
  if (reported === null) return { state: "no_usage_read", detail: "the service's usage could not be read, so the reason is unknown" };
  const { report } = host;
  if (report === null) return { state: "no_sample", detail: "the host's newest sample could not be read, so the reason is unknown" };
  if (report.retiredAtMs !== null) return { state: "stale", detail: `the host was retired at ${new Date(report.retiredAtMs).toISOString()}, so it reports nothing any more` };
  const age = nowMs - report.receivedAtMs;
  if (age > report.staleAfterMs) return { state: "stale", detail: `the host's newest sample is ${ageText(age)} old (${new Date(report.receivedAtMs).toISOString()}), so the host is offline or not uploading and the reason is unknown` };
  if (report.noHierarchy) return { state: "not_applicable", detail: "the host agent has no cgroup v2 hierarchy to read, so no service has cgroup data on this host" };
  const entry = report.listed.get(service);
  if (entry === "measured") return { state: "not_in_window", detail: "the host agent reads this service, but it reported no usage in this window" };
  if (entry === "unavailable") return { state: "unavailable", detail: `the host agent lists ${service} but its cgroup cannot be read; check that the unit exists on the host${unit === null ? "" : ` and matches ${unit}`}` };
  const names = [...report.listed.keys()].sort();
  const lists = names.length === 0 ? "the host agent lists no services" : `the host agent lists only ${names.join(", ")}`;
  if (unit === null) return { state: "not_listed", detail: `${lists}; register a unit and add {"name":"${service}","unit":UNIT} to the agent's services` };
  if (!unitNamesCgroup(unit)) return { state: "invalid_unit", detail: `unit ${unit} names no cgroup (use openrc.NAME, NAME.service, NAME.scope or NAME.slice); ${lists}` };
  return { state: "not_listed", detail: `${lists}; add {"name":"${service}","unit":"${unit}"} to the agent's services` };
}
