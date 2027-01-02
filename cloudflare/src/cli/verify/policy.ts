import { COMPARISON_WINDOWS, type ComparisonWindow } from "../../deployments/compare.ts";
import { OPERATION, WORK_KEY } from "../../observe/ingest/model.ts";
import { SERVICE_LEVEL_METRICS, SERVICE_WORK_METRICS } from "../../deployments/service-metrics.ts";

export const POLICY_SCHEMA = "statsctl-policy/1";
export const MIN_CHANGE_PERCENT = 10;
export const MAX_POLICY_BYTES = 64 * 1024;

export class PolicyError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "PolicyError";
  }
}

function fail(message: string): never {
  throw new PolicyError(message);
}

function record(value: unknown, where: string): Readonly<Record<string, unknown>> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) fail(`${where} must be an object`);
  return value as Readonly<Record<string, unknown>>;
}

function noUnknown(fields: Readonly<Record<string, unknown>>, allowed: readonly string[], where: string): void {
  for (const key of Object.keys(fields)) if (!allowed.includes(key)) fail(`${where} has unknown field ${key}`);
}

function text(value: unknown, name: string, min: number, max: number): string {
  if (typeof value !== "string" || value.trim() !== value || value.length < min || value.length > max) fail(`${name} must be a trimmed string of ${min} to ${max} characters`);
  return value;
}

function oneOf<T extends string>(value: unknown, allowed: readonly T[], name: string): T {
  const found = allowed.find(item => item === value);
  if (found === undefined) fail(`${name} must be one of ${allowed.join(", ")}`);
  return found;
}

function number(value: unknown, name: string): number {
  if (typeof value !== "number" || !Number.isFinite(value)) fail(`${name} must be a finite number`);
  return value;
}

export interface ServicePolicy {
  readonly schema: typeof POLICY_SCHEMA;
  readonly id: string;
  readonly hypothesis: string;
  readonly service: string;
  readonly metric: string;
  readonly operation: string | null;
  readonly work: string | null;
  readonly direction: "decrease" | "increase";
  readonly minChangePercent: number;
  readonly floor: number;
  readonly window: ComparisonWindow;
}

const SERVICE_POLICY_FIELDS = ["schema", "id", "hypothesis", "service", "metric", "operation", "work", "direction", "minChangePercent", "floor", "window"];

export function parseServicePolicyText(source: string): ServicePolicy {
  if (new TextEncoder().encode(source).byteLength > MAX_POLICY_BYTES) fail(`the policy is larger than ${MAX_POLICY_BYTES} bytes`);
  let parsed: unknown;
  try {
    parsed = JSON.parse(source);
  } catch {
    fail("the policy is not valid JSON");
  }
  const fields = record(parsed, "the policy");
  noUnknown(fields, SERVICE_POLICY_FIELDS, "the policy");
  if (fields["schema"] !== POLICY_SCHEMA) fail(`schema must be ${POLICY_SCHEMA}`);
  const id = text(fields["id"], "id", 1, 64);
  if (!/^[a-z][a-z0-9-]*$/u.test(id)) fail("id must be lowercase letters, digits, and hyphens, starting with a letter");
  const hypothesis = text(fields["hypothesis"], "hypothesis", 10, 500);
  const service = text(fields["service"], "service", 1, 32);
  if (!/^[a-z][a-z0-9-]{0,31}$/u.test(service)) fail("service must be a service name such as stats-node");
  const rawMetric = fields["metric"];
  const level = SERVICE_LEVEL_METRICS.find(entry => entry.metric === rawMetric);
  const work = SERVICE_WORK_METRICS.find(entry => entry.metric === rawMetric);
  const metric = typeof rawMetric === "string" ? rawMetric : "";
  if (level === undefined && work === undefined) fail(`metric must be one of ${[...SERVICE_LEVEL_METRICS, ...SERVICE_WORK_METRICS].map(entry => entry.metric).join(", ")}`);
  let operation: string | null = null;
  let workKey: string | null = null;
  if (level !== undefined) {
    if (fields["operation"] !== undefined || fields["work"] !== undefined) fail(`${metric} is a resource-level metric; remove operation and work`);
  } else {
    const rawOperation = fields["operation"];
    if (typeof rawOperation !== "string" || !OPERATION.test(rawOperation)) fail("operation must be a 1-64 character lowercase operation label starting with a letter");
    operation = rawOperation;
    if (work!.needsWork) {
      const rawWork = fields["work"];
      if (typeof rawWork !== "string" || !WORK_KEY.test(rawWork)) fail("work must be a 1-32 character lowercase work key starting with a letter");
      workKey = rawWork;
    } else if (fields["work"] !== undefined) {
      fail(`${metric} is per successful event; remove work`);
    }
  }
  const direction = oneOf(fields["direction"], ["decrease", "increase"] as const, "direction");
  const minChangePercent = number(fields["minChangePercent"], "minChangePercent");
  if (minChangePercent < MIN_CHANGE_PERCENT) fail(`minChangePercent must be at least ${MIN_CHANGE_PERCENT}; a lower bar is not evidence`);
  if (minChangePercent > 1000) fail("minChangePercent must be at most 1000");
  const window = oneOf(fields["window"], Object.keys(COMPARISON_WINDOWS) as ComparisonWindow[], "window");
  const minimum = (level ?? work!).floor;
  const floor = number(fields["floor"], "floor");
  if (floor < minimum) fail(`floor for ${metric} must be at least its default ${minimum}`);
  return { schema: POLICY_SCHEMA, id, hypothesis, service, metric, operation, work: workKey, direction, minChangePercent, floor, window };
}
