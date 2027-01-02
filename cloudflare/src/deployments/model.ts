/** Immutable deployment events; a rollback is a new event referencing an old version. */
export interface DeploymentVersion {
  readonly id: string;
  readonly percentage: number;
}

export interface Deployment {
  readonly id: string;
  readonly atMs: number;
  readonly source: string;
  readonly message: string | null;
  readonly versions: readonly DeploymentVersion[];
  readonly deferred: boolean;
}

export interface VersionMetadata {
  readonly id: string;
  readonly tag: string | null;
  readonly message: string | null;
}

export interface DeploymentSync {
  readonly lastAttemptAtMs: number;
  readonly lastSuccessAtMs: number | null;
  readonly error: string | null;
  readonly truncated: boolean;
}

export interface DeploymentHistory {
  readonly projectId: string;
  readonly worker: string;
  readonly enabled: boolean;
  readonly sync: DeploymentSync | null;
  readonly deployments: readonly Deployment[];
  readonly versions: readonly VersionMetadata[];
}

export type LatestDeployment =
  | { readonly status: "none" | "unavailable" }
  | { readonly status: "available"; readonly deployment: Deployment; readonly versions: readonly VersionMetadata[] };

export const DEPLOYMENT_RETENTION_MS = 30 * 86_400_000;
export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function record(value: unknown): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) throw new Error("invalid deployment response");
  return value as Record<string, unknown>;
}

function isControl(code: number): boolean {
  return code <= 0x1f || code === 0x7f;
}

export function annotation(value: unknown, maximum: number): string | null {
  // Messages can contain line breaks. Keep them as plain text, never HTML or URLs.
  if (value === undefined || value === null) return null;
  if (typeof value !== "string" || value.length > maximum) throw new Error("invalid deployment annotation");
  return Array.from(value, character => isControl(character.charCodeAt(0)) ? " " : character).join("");
}

export function singleVersion(deployment: Deployment): boolean {
  return deployment.versions.length === 1 && deployment.versions[0]?.percentage === 100;
}
