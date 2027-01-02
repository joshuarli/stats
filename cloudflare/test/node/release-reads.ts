import { createHash } from "node:crypto";
import type { InstallationCore } from "../../src/core/installation/installation.ts";

export interface RecordedRead {
  readonly atMs: number;
  readonly path: string;
  readonly status: number;
  readonly headers: Readonly<Record<string, string>>;
  /** The whole body when it is short text, else its length and SHA-256, which stand for every byte of it. */
  readonly body: string;
}

/** Every host, service and history read the dashboard and statsctl make of one installation, at each of the given times. */
export async function recordReads(core: Pick<InstallationCore, "fetch">, setNow: (ms: number) => void, timesMs: readonly number[], hostIds: readonly string[], services: readonly string[]): Promise<RecordedRead[]> {
  const reads: RecordedRead[] = [];
  for (const atMs of timesMs) {
    setNow(atMs);
    const paths = [
      "/hosts", "/admin/hosts", "/services",
      ...hostIds.flatMap(hostId => [
        `/hosts/${hostId}/latest`, `/hosts/${hostId}/system`,
        ...["range=1h", "range=24h", "range=7d", "range=30d", `from=${atMs - 600_000}&to=${atMs}`].map(window => `/hosts/${hostId}/history?${window}&kinds=summary,disks,nets,filesystems,block&volume=1`),
        `/hosts/${hostId}/services?fromMs=${atMs - 3_600_000}&toMs=${atMs}`
      ]),
      ...services.flatMap(name => [`/services/${name}`, `/services/${name}/deployments`, `/services/${name}/health/transitions`])
    ];
    for (const path of paths) {
      const response = await core.fetch(new Request(`https://installation${path}`));
      const body = new Uint8Array(await response.arrayBuffer());
      const text = response.headers.get("content-type") === "application/json" && body.byteLength <= 1500;
      reads.push({ atMs, path, status: response.status, headers: Object.fromEntries([...response.headers].sort(([left], [right]) => left < right ? -1 : 1)), body: text ? new TextDecoder().decode(body) : `${body.byteLength} bytes, sha256 ${createHash("sha256").update(body).digest("hex")}` });
    }
  }
  return reads;
}
