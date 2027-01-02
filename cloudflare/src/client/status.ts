import type { Host } from "./api";
import type { Tone } from "./components/ui";

export interface HostStatus {
  readonly label: "online" | "stale" | "offline" | "revoked" | "retired" | "unknown" | "no samples";
  readonly tone: Tone;
}

export function statusFor(host: Host | undefined, latestAt: number | null): HostStatus {
  if (host === undefined) return { label: "unknown", tone: "warn" };
  if (host.retired !== undefined) return { label: "retired", tone: "neutral" };
  if (host.revoked) return { label: "revoked", tone: "bad" };
  switch (host.freshness) {
    case "offline": return { label: "offline", tone: "bad" };
    case "unknown": return { label: "unknown", tone: "warn" };
    case "awaiting-first-observation": return { label: "no samples", tone: "neutral" };
    case "stale": return { label: "stale", tone: "warn" };
    case "reporting":
    case undefined: break;
  }
  if (host.online) return { label: "online", tone: "ok" };
  return latestAt === null ? { label: "no samples", tone: "neutral" } : { label: "stale", tone: "warn" };
}
