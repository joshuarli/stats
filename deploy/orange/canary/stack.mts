import { startContainerSession } from "./container.mts";
import { randomBytes } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { OBSERVE_OUTPUT, STATS_OUTPUT } from "../../../cloudflare/local/topology.ts";
import { GATEWAY_IDENTITY_HEADER, GATEWAY_SECRET_HEADER } from "../../../cloudflare/src/cloudflare/gateway.ts";
import { ORANGE_ROOT, generate } from "../generate.mts";
import { freePort, startSession, type Session } from "../session.mts";

/** Worker outputs a stack serves: its app release's, or the working tree's built Workers. */
export const appOutputs = (appRoot: string | undefined) => appRoot === undefined ? { stats: STATS_OUTPUT, observe: OBSERVE_OUTPUT } : { stats: join(appRoot, "stats"), observe: join(appRoot, "observe") };

/** Starts one canary stack. `appRoot` is an app release directory (deploy/orange/app-release.mts); without it the stack serves the working tree's built Workers. */
export async function startStack(stateDir: string, release: string, suppress = false, runtimeRoot = ORANGE_ROOT, container = false, infraVerifier?: string, appRoot?: string): Promise<Stack> {
  const secret = randomBytes(32).toString("hex");
  const generated = generate(stateDir, { kind: "dev", release, gatewaySecret: secret, nowMs: null }, "in-place", appOutputs(appRoot));
  if (suppress || infraVerifier !== undefined) {
    const descriptor = JSON.parse(readFileSync(generated.stats, "utf8"));
    if (suppress) delete descriptor.vars.APPLICATION_EVENTS_RELEASE;
    if (infraVerifier !== undefined) descriptor.vars.INFRA_METRICS_TOKEN_SHA256 = infraVerifier;
    writeFileSync(generated.stats, JSON.stringify(descriptor));
  }
  const port = await freePort();
  const session = container ? await startContainerSession(stateDir, port, runtimeRoot, appRoot) : await startSession(stateDir, port, { runtimeRoot });
  return { stateDir, release, runtimeRoot, appRoot, historyRuns: [] as unknown[], recovered: false, infraEnabled: infraVerifier !== undefined, origin: session.origin, session, headers: { [GATEWAY_SECRET_HEADER]: secret, [GATEWAY_IDENTITY_HEADER]: "user:canary@example.com" }, stop: session.stop };
}
export type Stack = {
  stateDir: string;
  release: string;
  runtimeRoot: string;
  appRoot: string | undefined;
  historyRuns: unknown[];
  recovered: boolean;
  infraEnabled: boolean;
  origin: string;
  session: Session | Awaited<ReturnType<typeof startContainerSession>>;
  headers: { [GATEWAY_SECRET_HEADER]: string; [GATEWAY_IDENTITY_HEADER]: string };
  stop: Session["stop"];
  closureDigest?: string;
};
