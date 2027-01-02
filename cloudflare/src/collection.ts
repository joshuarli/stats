import { HOUR_MS, MINUTE_MS, RAW_STEP_MS, type FreshnessState } from "./limits.ts";

/** Metric groups an agent can be told not to read. A disabled group is absent from samples and is not reported as unavailable. */
export const COLLECTION_FAMILIES = ["cpu", "load", "mem", "uptime", "disks", "nets", "psi", "filesystems", "block", "gpu", "power", "services"] as const;
export type CollectionFamily = (typeof COLLECTION_FAMILIES)[number];

/** Every supported host can read these, so a host with one of them enabled always has a metric to send. */
const BASE_FAMILIES: readonly CollectionFamily[] = ["cpu", "load", "mem", "uptime"];

export interface CollectionSettings {
  readonly sampleIntervalMs: number;
  readonly uploadIntervalMs: number;
  readonly requestTimeoutMs: number;
  readonly maxQueueSamples: number;
  readonly families: readonly CollectionFamily[];
}

export const COLLECTION_PROFILES = {
  persistent: { sampleIntervalMs: RAW_STEP_MS, uploadIntervalMs: 30_000, requestTimeoutMs: 10_000, maxQueueSamples: 16, families: COLLECTION_FAMILIES },
  economical: { sampleIntervalMs: MINUTE_MS, uploadIntervalMs: 5 * MINUTE_MS, requestTimeoutMs: 10_000, maxQueueSamples: 120, families: COLLECTION_FAMILIES },
  ephemeral: { sampleIntervalMs: RAW_STEP_MS, uploadIntervalMs: 20_000, requestTimeoutMs: 5_000, maxQueueSamples: 64, families: COLLECTION_FAMILIES }
} as const satisfies Record<string, CollectionSettings>;
export type CollectionProfile = keyof typeof COLLECTION_PROFILES;

export interface Collection extends CollectionSettings {
  readonly profile: CollectionProfile;
}

/** The same ranges the agent enforces in agent/src/config.rs; fixtures/collection/settings.json holds the two equal. */
export const COLLECTION_BOUNDS = {
  sampleIntervalMs: { min: RAW_STEP_MS, max: HOUR_MS },
  uploadIntervalMs: { min: 10_000, max: HOUR_MS },
  requestTimeoutMs: { min: 100, max: 30_000 },
  maxQueueSamples: { min: 1, max: 256 }
} as const;
type BoundedSetting = keyof typeof COLLECTION_BOUNDS;
const BOUNDED = Object.keys(COLLECTION_BOUNDS) as readonly BoundedSetting[];

/** An upload that starts less than this after a sample is due could go out without it. */
const UPLOAD_MARGIN_MS = 5_000;
const COLLECTION_KEYS: ReadonlySet<string> = new Set(["profile", ...BOUNDED, "families"]);

export type CollectionResult = { readonly ok: true; readonly collection: Collection } | { readonly ok: false; readonly message: string };

const invalid = (message: string): CollectionResult => ({ ok: false, message });

function parseFamilies(value: unknown): readonly CollectionFamily[] | null {
  if (!Array.isArray(value) || !value.every(entry => (COLLECTION_FAMILIES as readonly unknown[]).includes(entry))) return null;
  const chosen = new Set(value as CollectionFamily[]);
  return chosen.size === value.length && BASE_FAMILIES.some(family => chosen.has(family)) ? COLLECTION_FAMILIES.filter(family => chosen.has(family)) : null;
}

/** Resolves `{ profile, ...overrides }` to the settings a host is registered with. */
export function parseCollection(value: unknown): CollectionResult {
  if (typeof value !== "object" || value === null || Array.isArray(value)) return invalid("collection must be an object with a profile and optional overrides");
  const record = value as Record<string, unknown>;
  const unknown = Object.keys(record).find(key => !COLLECTION_KEYS.has(key));
  if (unknown !== undefined) return invalid(`collection does not take ${JSON.stringify(unknown.slice(0, 64))}`);
  const profile = record["profile"];
  if (typeof profile !== "string" || !Object.hasOwn(COLLECTION_PROFILES, profile)) return invalid(`collection.profile must be one of ${Object.keys(COLLECTION_PROFILES).join(", ")}`);
  const settings: Record<BoundedSetting, number> & { families: readonly CollectionFamily[] } = { ...COLLECTION_PROFILES[profile as CollectionProfile] };
  for (const key of BOUNDED) {
    const override = record[key];
    if (override === undefined) continue;
    const { min, max } = COLLECTION_BOUNDS[key];
    if (typeof override !== "number" || !Number.isSafeInteger(override) || override < min || override > max) return invalid(`collection.${key} must be an integer from ${min} to ${max}`);
    settings[key] = override;
  }
  if (settings.uploadIntervalMs < settings.sampleIntervalMs + UPLOAD_MARGIN_MS) return invalid(`collection.uploadIntervalMs must be at least ${UPLOAD_MARGIN_MS} ms more than sampleIntervalMs, so that every upload has a sample to send`);
  if (settings.maxQueueSamples * settings.sampleIntervalMs < settings.uploadIntervalMs) return invalid("collection.maxQueueSamples must hold the samples of one upload interval");
  if (record["families"] !== undefined) {
    const families = parseFamilies(record["families"]);
    if (families === null) return invalid(`collection.families must be distinct names from ${COLLECTION_FAMILIES.join(", ")}, with at least one of ${BASE_FAMILIES.join(", ")}`);
    settings.families = families;
  }
  return { ok: true, collection: { profile: profile as CollectionProfile, ...settings } };
}

export interface FreshnessLimits {
  readonly staleAfterMs: number;
  readonly offlineAfterMs: number;
}

export interface Freshness extends FreshnessLimits {
  readonly state: FreshnessState;
  readonly reason: string;
}

/** One late upload keeps a host reporting; three missed uploads make it offline. */
export function freshnessLimits({ sampleIntervalMs, uploadIntervalMs }: CollectionSettings): FreshnessLimits {
  const toleranceMs = Math.min(5 * MINUTE_MS, Math.max(RAW_STEP_MS, sampleIntervalMs, uploadIntervalMs / 2));
  return { staleAfterMs: uploadIntervalMs + toleranceMs, offlineAfterMs: 3 * uploadIntervalMs + toleranceMs };
}

export interface HostReceipts {
  readonly revoked: boolean;
  /** When the receiver last accepted a sample, by its own clock. */
  readonly lastReceivedAtMs: number | null;
  /** When the receiver last refused every sample of an authenticated upload, by its own clock. */
  readonly lastRejectedAtMs: number | null;
}

/** Judges a host from receiver times only; the sender's clock never decides. */
export function hostFreshness(collection: CollectionSettings, receipts: HostReceipts, nowMs: number): Freshness {
  const limits = freshnessLimits(collection);
  const state = (state: FreshnessState, reason: string): Freshness => ({ state, reason, ...limits });
  const { revoked, lastReceivedAtMs, lastRejectedAtMs } = receipts;
  if (revoked) return state("unknown", "the credential is revoked, so the host cannot report");
  const refused = lastRejectedAtMs !== null && (lastReceivedAtMs === null || lastRejectedAtMs > lastReceivedAtMs) && nowMs - lastRejectedAtMs <= limits.staleAfterMs;
  const refusal = "the host uploads, but every sample of its newest upload was refused; compare its clock with the receiver's";
  if (lastReceivedAtMs === null) return refused ? state("unknown", refusal) : state("awaiting-first-observation", "no sample has been accepted from this host");
  const ageMs = nowMs - lastReceivedAtMs;
  if (ageMs < -limits.staleAfterMs) return state("unknown", "the last receipt is later than the receiver's clock");
  if (ageMs <= limits.staleAfterMs) return state("reporting", "a sample arrived within the registered upload interval and its tolerance");
  if (refused) return state("unknown", refusal);
  if (ageMs <= limits.offlineAfterMs) return state("stale", "an upload is overdue");
  return state("offline", "at least three uploads are overdue");
}

/** The history step of a host at one resolution: never finer than its own sample interval, so a slower host shows no invented gaps. */
export function historyStepMs(resolutionMs: number, collection: CollectionSettings | null): number {
  if (collection === null) return resolutionMs;
  if (resolutionMs === RAW_STEP_MS) return collection.sampleIntervalMs;
  return Math.ceil(Math.max(resolutionMs, collection.sampleIntervalMs) / resolutionMs) * resolutionMs;
}
