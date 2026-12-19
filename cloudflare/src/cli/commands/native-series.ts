import { INFRA_SERVICE } from "../../../../packages/infra-collector/src/contract.ts";
import { nativeCatalog } from "../../metrics/catalog.ts";
import { RANGE_MS, RANGES, type RangeKey } from "../../limits.ts";
import { transportError, usageError } from "../exit.ts";
import { HISTORY_BODY_LIMIT } from "../http.ts";
import { defineCommand } from "../registry.ts";
import { table, timeText } from "../text.ts";

export interface NativeSeriesPayload {
  readonly family: string;
  readonly fromMs: number;
  readonly toMs: number;
  readonly points: readonly { readonly atMs: number; readonly identity: unknown; readonly value: unknown }[];
}

function decode(value: unknown): NativeSeriesPayload {
  if (value === null || typeof value !== "object") throw new Error("expected a native series object");
  const record = value as Record<string, unknown>;
  const listed = record["identities"];
  if (typeof record["family"] !== "string" || !Number.isSafeInteger(record["fromMs"]) || !Number.isSafeInteger(record["toMs"]) || !Array.isArray(listed) || !Array.isArray(record["points"])) throw new Error("invalid native series");
  const identities: readonly unknown[] = listed;
  return {
    family: record["family"],
    fromMs: record["fromMs"] as number,
    toMs: record["toMs"] as number,
    points: record["points"].map((point: unknown) => {
      if (point === null || typeof point !== "object") throw new Error("invalid native sample");
      const row = point as Record<string, unknown>;
      const identity = row["identity"];
      if (!Number.isSafeInteger(row["atMs"]) || !Object.hasOwn(row, "value") || !Number.isSafeInteger(identity) || (identity as number) < 0 || (identity as number) >= identities.length) throw new Error("invalid native sample");
      return { atMs: row["atMs"] as number, identity: identities[identity as number], value: row["value"] };
    })
  };
}

function window(value: string | undefined): RangeKey {
  const found = RANGES.find(range => range === (value ?? "1h"));
  if (found === undefined) throw usageError(`--window must be one of ${RANGES.join(", ")}`);
  return found;
}

function display(value: unknown): string {
  if (value === null) return "-";
  if (typeof value === "object") return JSON.stringify(value);
  if (typeof value === "function") return value.toString();
  if (typeof value === "string") return value;
  if (typeof value === "number" || typeof value === "bigint" || typeof value === "boolean" || typeof value === "symbol") return String(value);
  return "undefined";
}

export const nativeSeriesCommand = defineCommand<NativeSeriesPayload>({
  name: "native series",
  summary: "read native runtime samples with release and process identity",
  description: [
    "Reads one native runtime metric family over a trailing window from the authenticated Stats origin.",
    "Each point carries the release, source commit, Node version and process start time recorded with the sample, so two releases can be compared without guessing which process produced a value."
  ],
  access: "read",
  targets: ["node"],
  options: {
    family: { type: "string", placeholder: "FAMILY", description: `one of ${Object.keys(nativeCatalog).join(", ")}` },
    window: { type: "string", placeholder: "RANGE", default: "1h", description: `trailing window ending now: ${RANGES.join(", ")}` }
  },
  examples: ["statsctl native series --family rss_bytes", "statsctl native series --family event_loop_delay_p99_ns --window 24h --json"],
  limitations: ["The read path serves the last 24 hours or 8,640 samples per family, whichever ends first."],
  async run(context) {
    const family = context.option("family");
    if (family === undefined || family === "") throw usageError("--family is required");
    if (!Object.hasOwn(nativeCatalog, family)) throw usageError(`unknown family ${family}`);
    const selected = window(context.option("window"));
    const toMs = context.now();
    const fromMs = toMs - RANGE_MS[selected];
    const path = `/api/observe/${INFRA_SERVICE}/metrics/native?family=${encodeURIComponent(family)}&from=${fromMs}&to=${toMs}`;
    const fetched = await context.http.getJson(path, decode, { bodyLimit: HISTORY_BODY_LIMIT });
    if (fetched.kind !== "ok") throw transportError("contract", "the native series route answered not-modified to an unconditional request");
    return { payload: fetched.value };
  },
  render({ family, fromMs, toMs, points }) {
    if (points.length === 0) return [`no native ${family} samples from ${timeText(fromMs)} to ${timeText(toMs)}`];
    const rows: string[][] = [["time", "value", "release", "source", "node", "started"]];
    for (const point of points.slice(-50)) {
      const identity = point.identity === null || typeof point.identity !== "object" ? {} : point.identity as Record<string, unknown>;
      const started = typeof identity["processStartMs"] === "number" ? timeText(identity["processStartMs"]) : "-";
      rows.push([timeText(point.atMs), display(point.value), display(identity["release"] ?? null), display(identity["sourceCommit"] ?? null), display(identity["node"] ?? null), started]);
    }
    return [`native ${family} from ${timeText(fromMs)} to ${timeText(toMs)}, ${points.length} sample(s), newest last`, ...table(rows)];
  }
});
