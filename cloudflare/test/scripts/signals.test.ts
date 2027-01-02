import { describe, it as test } from "node:test";
import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { LOG_CALL, untilExists, withWorkspace, type Outcome, type Script } from "./harness.ts";

const BLOCKING = `${LOG_CALL}touch "$STUB_BLOCKED"\nturns=0\nwhile [ ! -e "$STUB_BLOCKED.signalled" ] && [ "$turns" -lt 300 ]; do sleep 0.1; turns=$((turns + 1)); done\n`;
const MAKE = `${LOG_CALL}mkdir -p dist\nprintf 'bundle\\n' > dist/statsctl.mjs\n`;

async function interrupt(script: Script, args: readonly string[], signal: NodeJS.Signals): Promise<Outcome> {
  return withWorkspace(async workspace => {
    workspace.installIac(BLOCKING);
    workspace.install("make", MAKE);
    await workspace.commit();
    return workspace.run(script, args, { IAC_ROOT: workspace.iacRoot }, async (blocked, kill) => {
      await untilExists(blocked);
      kill(signal);
      writeFileSync(`${blocked}.signalled`, "");
    });
  });
}

await describe("signals", { concurrency: true }, () => {
  for (const signal of ["SIGHUP", "SIGINT", "SIGTERM"] as const) {
    void test(`observer/deploy.sh removes its scratch state on ${signal}, then dies by ${signal} so a calling shell or make loop stops too`, async () => {
      const outcome = await interrupt("observer/deploy.sh", [], signal);
      assert.deepEqual([outcome.code, outcome.signal], [null, signal]);
      assert.deepEqual(outcome.leftovers, []);
      assert.deepEqual(outcome.log.map(line => line.split(" ").slice(0, 2).join(" ")), ["make --no-print-directory", "iac package"]);
    });
  }
});
