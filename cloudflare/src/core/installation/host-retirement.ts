import type { SqlDatabase, SqlValue } from "../sql.ts";
import { printable, validName } from "./responses.ts";
import { exactObject, parseJson } from "./services.ts";

/** Retirement is final: the credential never works again, while the host's history stays readable until ordinary retention removes it. */
export interface HostRetirement {
  /** When the receiver recorded it, by its own clock. */
  readonly atMs: number;
  readonly reason: string;
}

export const MAX_RETIREMENT_BODY_BYTES = 4096;
const MAX_REASON_LENGTH = 200;
const PAGE_DEFAULT = 100;
const PAGE_MAX = 500;
const CURSOR = /^(\d{1,15})_(h_[0-9a-f]{32})$/u;
const PARAMETERS: ReadonlySet<string> = new Set(["name", "limit", "before"]);
export const RETIREMENT_RULE = `body must be an object with reason, 1-${MAX_REASON_LENGTH} printable characters`;
export const RETIRED_PAGE_RULE = `retired hosts take name, limit from 1 to ${PAGE_MAX}, and before, the next value of the previous page`;

export function retirementReason(text: string): string | null {
  const reason = exactObject(parseJson(text), new Set(["reason"]))?.["reason"];
  return typeof reason === "string" && printable(reason.trim(), MAX_REASON_LENGTH) ? reason.trim() : null;
}

export interface RetiredQuery {
  readonly name: string | null;
  readonly limit: number;
  readonly before: { readonly atMs: number; readonly hostId: string } | null;
}

export function retiredQuery(params: URLSearchParams): RetiredQuery | null {
  if ([...params.keys()].some(key => !PARAMETERS.has(key))) return null;
  const name = params.get("name");
  const limit = params.get("limit") ?? String(PAGE_DEFAULT);
  const before = params.get("before");
  const cursor = before === null ? null : CURSOR.exec(before);
  if ((name !== null && !validName(name)) || !/^\d{1,3}$/u.test(limit) || Number(limit) < 1 || Number(limit) > PAGE_MAX || (before !== null && cursor === null)) return null;
  return { name, limit: Number(limit), before: cursor === null ? null : { atMs: Number(cursor[1]), hostId: cursor[2]! } };
}

/** One page of retired hosts, newest retirement first, and the cursor of the next one. */
export function readRetiredHosts<Row extends { readonly host_id: string; readonly retired_at_ms: number | null }>(sql: SqlDatabase, { name, limit, before }: RetiredQuery): { rows: Row[]; next: string | null } {
  const filters = ["retired_at_ms IS NOT NULL"];
  const values: SqlValue[] = [];
  if (before !== null) {
    filters.push("(retired_at_ms, host_id) < (?, ?)");
    values.push(before.atMs, before.hostId);
  }
  if (name !== null) {
    filters.push("name = ?");
    values.push(name);
  }
  const rows = sql.rows<Row>(`SELECT * FROM hosts WHERE ${filters.join(" AND ")} ORDER BY retired_at_ms DESC, host_id DESC LIMIT ?`, ...values, limit + 1);
  const page = rows.slice(0, limit);
  const last = page.at(-1);
  return { rows: page, next: rows.length > limit && last !== undefined ? `${last.retired_at_ms}_${last.host_id}` : null };
}
