export type CgroupState = "reported" | "not_in_window" | "not_applicable" | "unavailable" | "invalid_unit" | "not_listed" | "no_sample";

export const CGROUP_LABEL: Readonly<Record<CgroupState, string>> = {
  reported: "reported",
  not_in_window: "no usage in this window",
  not_applicable: "not applicable, host has no cgroups",
  unavailable: "listed but unreadable",
  invalid_unit: "registered unit names no cgroup",
  not_listed: "not listed by the host agent",
  no_sample: "host sample unreadable"
};

export interface CgroupStatus {
  readonly state: CgroupState;
  readonly detail: string;
}

/** What a host agent's newest sample says about cgroup services: which names it lists and whether it could read a cgroup hierarchy at all. */
export interface HostCgroupReport {
  readonly noHierarchy: boolean;
  readonly listed: ReadonlyMap<string, "measured" | "unavailable">;
}

const CGROUP_UNIT = /^(?:openrc\.[^.].*|.+\.(?:service|scope|slice))$/u;

export function decodeHostCgroupReport(value: unknown): HostCgroupReport {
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
  return { noHierarchy: (sample.unavailable as unknown[] | undefined)?.includes("services") === true, listed };
}

export function unitNamesCgroup(unit: string): boolean {
  return CGROUP_UNIT.test(unit);
}

/**
 * Says why a registered service has or lacks cgroup data on one host. The host agent's own services list, not the registered unit,
 * decides what it reports; the unit is display metadata until the agent configuration repeats it.
 */
export function cgroupStatus(input: { readonly service: string; readonly unit: string | null; readonly reported: boolean; readonly report: HostCgroupReport | null }): CgroupStatus {
  const { service, unit, reported, report } = input;
  if (reported) return { state: "reported", detail: "cgroup usage reported in this window" };
  if (report === null) return { state: "no_sample", detail: "the host's newest sample could not be read, so the reason is unknown" };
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
