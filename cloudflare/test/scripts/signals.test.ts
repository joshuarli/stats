import { describe, it as test } from "node:test";
import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { LOG_CALL, untilExists, withWorkspace, type Outcome, type Script } from "./harness.ts";

const BLOCKING = `${LOG_CALL}touch "$STUB_BLOCKED"\nturns=0\nwhile [ ! -e "$STUB_BLOCKED.signalled" ] && [ "$turns" -lt 300 ]; do sleep 0.1; turns=$((turns + 1)); done\n`;
const MAKE = `${LOG_CALL}mkdir -p dist\nprintf 'bundle\\n' > dist/statsctl.mjs\n`;
const IAC_SCRIPTS: readonly Script[] = ["deploy-host.sh", "observer/deploy.sh", "native/recovery-deploy.sh"];

async function interrupt(script: Script, args: readonly string[], signal: NodeJS.Signals): Promise<Outcome> {
  return withWorkspace(async workspace => {
    const iac = IAC_SCRIPTS.includes(script);
    if (iac) {
      workspace.installIac(BLOCKING);
      workspace.install("make", MAKE);
      await workspace.commit();
    }
    workspace.install("ssh", BLOCKING);
    workspace.install("curl", BLOCKING);
    workspace.install("cf", "echo token\n");
    return workspace.run(script, args, iac ? { IAC_ROOT: workspace.iacRoot } : {}, async (blocked, kill) => {
      await untilExists(blocked);
      kill(signal);
      writeFileSync(`${blocked}.signalled`, "");
    });
  });
}

const SCRIPTS = [
  { script: "deployed-smoke.sh", args: [] },
  { script: "add-host.sh", args: ["lab", "root@lab"] },
  { script: "deploy-host.sh", args: ["threadripper"] },
  { script: "observer/deploy.sh", args: [] },
  { script: "native/recovery-deploy.sh", args: [] }
] as const;

await describe("signals", { concurrency: true }, () => {
  for (const { script, args } of SCRIPTS) {
    for (const signal of ["SIGHUP", "SIGINT", "SIGTERM"] as const) {
      void test(`${script} removes its scratch state on ${signal}, then dies by ${signal} so a calling shell or make loop stops too`, async () => {
        const outcome = await interrupt(script, args, signal);        assert.deepEqual([outcome.code, outcome.signal], [null, signal]);
        assert.deepEqual(outcome.leftovers, []);
        if (IAC_SCRIPTS.includes(script)) assert.deepEqual(outcome.log.map(line => line.split(" ").slice(0, 2).join(" ")), [...(script === "observer/deploy.sh" ? ["make --no-print-directory"] : []), "iac package"]);
        else assert.equal(outcome.log.length, 1);
      });
    }
  }
});
