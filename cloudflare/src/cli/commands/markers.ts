import type { Deployment } from "../../deployments/model.ts";

export const PROJECT_ID = /^[a-z][a-z0-9-]{0,31}$/u;

export function newestFirst(deployments: readonly Deployment[]): Deployment[] {
  return [...deployments].sort((a, b) => b.atMs - a.atMs || a.id.localeCompare(b.id));
}
