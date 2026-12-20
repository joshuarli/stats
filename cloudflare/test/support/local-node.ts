// A loopback Stats Node backend for local onboarding: no network beyond 127.0.0.1, no credentials.
// Usage: node --experimental-strip-types test/support/local-node.ts --state DIR   (run from cloudflare/)
// Prints one JSON line on stdout once ready, then serves until SIGINT or SIGTERM.
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { dirname, resolve } from "node:path";
import { parseArgs } from "node:util";
import { encodeFrame, type SourceBatch } from "../../src/ingest/encode.ts";
import { BUILT_ASSETS } from "../../src/node/assets.ts";
import { identityProxy, LOGIN, startNode, type Node } from "../cli/node-server.ts";

const FIXTURE = resolve(import.meta.dirname, "../../../fixtures/v2/sources/linux-normal.json");

export interface LocalNode {
  /** Where statsctl reads: the identity proxy. Use with STATSCTL_TARGET=node. */
  readonly statsUrl: string;
  /** Where producers post: the server itself; ingest needs no identity. */
  readonly ingestOrigin: string;
  readonly hostId: string;
  /** A healthy endpoint for `--health-url`: append `?service=NAME`, because the health contract echoes the service name. */
  readonly healthUrl: string;
  readonly close: () => Promise<void>;
}

function listening(server: Server): Promise<number> {
  return new Promise(done => server.listen(0, "127.0.0.1", () => done((server.address() as { port: number }).port)));
}

/**
 * The Node server refuses to start without a dashboard build, and the build needs workerd. When none exists,
 * serve a one-line stub and return the cleanup that removes exactly what was created; the API under test never reads it.
 */
function stubDashboard(): () => void {
  if (existsSync(BUILT_ASSETS)) return () => {};
  let created = BUILT_ASSETS;
  while (!existsSync(dirname(created))) created = dirname(created);
  mkdirSync(BUILT_ASSETS, { recursive: true });
  writeFileSync(resolve(BUILT_ASSETS, "index.html"), "<!doctype html><title>stub dashboard</title>\n");
  return () => rmSync(created, { recursive: true, force: true });
}

export async function startLocalNode(stateDir: string): Promise<LocalNode> {
  mkdirSync(stateDir, { recursive: true });
  const unstub = stubDashboard();
  const node: Node = await startNode(resolve(stateDir)).catch(error => { unstub(); throw error; });
  const ingestOrigin = `http://127.0.0.1:${node.port}`;
  const proxy = await identityProxy(node.port, []);
  const health = createServer((request, response) => {
    const service = new URL(request.url ?? "/", "http://localhost").searchParams.get("service") ?? "local-service";
    response.writeHead(200, { "content-type": "application/json", "cache-control": "no-store" });
    response.end(JSON.stringify({ status: "ok", service, checks: {} }));
  });
  const healthPort = await listening(health);
  const close = async (): Promise<void> => {
    proxy.closeAllConnections();
    proxy.close();
    health.closeAllConnections();
    health.close();
    node.child.kill("SIGTERM");
    await new Promise<void>(done => node.child.once("exit", () => done()));
    unstub();
  };
  try {
    const admin = { "content-type": "application/json", "tailscale-user-login": LOGIN };
    const created = await fetch(`${ingestOrigin}/api/v1/admin/hosts`, { method: "POST", headers: admin, body: JSON.stringify({ name: "local-host" }) });
    if (created.status !== 201) throw new Error(`host creation answered ${created.status}`);
    const host = await created.json() as { hostId: string; token: string };
    const source = JSON.parse(readFileSync(FIXTURE, "utf8")) as SourceBatch;
    const offset = BigInt(Date.now() - 60_000) - BigInt(String(source.samples.at(-1)!["atMs"]));
    const samples = source.samples.map(sample => ({ ...sample, atMs: (BigInt(String(sample["atMs"])) + offset).toString() }));
    const sent = await fetch(`${ingestOrigin}/ingest/v2/batches`, { method: "POST", headers: { authorization: `Bearer ${host.token}`, "content-type": "application/vnd.stats.ingest.v2" }, body: encodeFrame({ ...source, hostId: host.hostId, samples }) });
    if (sent.status !== 200) throw new Error(`fixture host batch answered ${sent.status}`);
    return { statsUrl: `http://localhost:${(proxy.address() as { port: number }).port}`, ingestOrigin, hostId: host.hostId, healthUrl: `http://127.0.0.1:${healthPort}/health`, close };
  } catch (error) {
    await close();
    throw error;
  }
}

if (import.meta.main) {
  const { values } = parseArgs({ options: { state: { type: "string" } }, strict: true });
  if (values.state === undefined) throw new Error("usage: local-node.ts --state DIR (under .work/tmp)");
  const local = await startLocalNode(values.state);
  console.log(JSON.stringify({ event: "ready", statsUrl: local.statsUrl, ingestOrigin: local.ingestOrigin, hostId: local.hostId, healthUrl: local.healthUrl }));
  const stop = (): void => { void local.close().then(() => process.exit(0)); };
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);
}
