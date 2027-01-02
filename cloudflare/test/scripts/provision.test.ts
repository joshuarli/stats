import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { test } from "node:test";
import { withWorkspace } from "./harness.ts";

for (const os of ["Darwin", "Linux"]) await test(`reprovisioning ${os} preserves optional collection settings`, async () => {
  await withWorkspace(async workspace => {
    const tree = resolve(workspace.tmp, "../..");
    mkdirSync(join(tree, "agent/target/release"), { recursive: true });
    mkdirSync(join(tree, "agent/contrib/launchd"), { recursive: true });
    writeFileSync(join(tree, "agent/target/release/stats"), "binary");
    writeFileSync(join(tree, "agent/dist/stats-9.9.9-aarch64-unknown-linux-musl"), "binary");
    copyFileSync(resolve(import.meta.dirname, "../../../agent/contrib/launchd/xyz.17166969.stats.plist"), join(tree, "agent/contrib/launchd/xyz.17166969.stats.plist"));
    const existing = { endpoint: "https://old.example.com", hostId: "h1", tokenFile: "/old/token", services: [{ name: "web", unit: "web.service" }], includeVirtualFilesystems: true, sampleIntervalMs: 1000, includeVirtualInterfaces: true };
    writeFileSync(join(workspace.state, "existing.json"), JSON.stringify(existing));
    writeFileSync(join(workspace.state, "ssh.mjs"), `
import { readFileSync, writeFileSync } from "node:fs";
const command = process.argv.at(-1);
const marker = command.match(/__STATS_STATUS_\\d+__/u)[0];
let output = "";
if (command.includes("uname -s")) output = "${os}";
else if (command.includes("uname -m")) output = "arm64";
else if (command.includes('printf %s')) output = "/home/owner";
else if (command.includes("cat >") && command.includes("agent.json.new")) writeFileSync(process.env.STUB_STATE + "/installed.json", readFileSync(0));
else if (command.includes("cat ") && command.includes("agent.json")) output = readFileSync(process.env.STUB_STATE + "/existing.json", "utf8");
else if (command.includes("id -u")) output = "1000";
if (output) process.stdout.write(output + "\\n");
process.stderr.write("\\n" + marker + "0\\n");
`);
    workspace.install("ssh", `exec '${process.execPath}' "$STUB_STATE/ssh.mjs" "$@"`);
    workspace.install("uname", `case "$1" in -s) echo Darwin;; -m) echo arm64;; esac`);
    workspace.install("cf", "echo access-token");
    workspace.install("curl", `n=$(cat "$STUB_STATE/receipts" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/receipts"; echo "{\\"hosts\\":[{\\"hostId\\":\\"h1\\",\\"name\\":\\"lab\\",\\"lastReceivedAtMs\\":$n}]}"`);
    const result = await workspace.run("add-host.sh", ["lab", "root@lab"], {});
    assert.equal(result.code, 0, result.stderr);
    const installed = JSON.parse(readFileSync(join(workspace.state, "installed.json"), "utf8"));
    assert.deepEqual(installed, { ...existing, endpoint: "https://stats.17166969.xyz", tokenFile: os === "Linux" ? "/etc/stats/token" : "/home/owner/.config/stats/token" });
  });
});

await test("add-host registers a collection profile and installs the settings the receiver resolved", async () => {
  const settings = { sampleIntervalMs: 60_000, uploadIntervalMs: 300_000, requestTimeoutMs: 10_000, maxQueueSamples: 120, families: ["cpu", "load"] };
  const economical = { profile: "economical", ...settings };
  const provision = async (options: { existing: boolean; listed?: boolean; known: object | null; registered: object | null; args: string[] }) => {
    let installed: Record<string, unknown> | null = null;
    let requests: string[] = [];
    const result = await withWorkspace(async workspace => {
      const existing = { endpoint: "https://old.example.com", hostId: "h1", tokenFile: "/etc/stats/token", sampleIntervalMs: 15_000, includeVirtualInterfaces: true };
      writeFileSync(join(workspace.state, "registered.json"), JSON.stringify({ hostId: "h1", token: "t", ...(options.registered === null ? {} : { collection: options.registered }) }));
      writeFileSync(join(workspace.state, "ssh.mjs"), `
import { readFileSync, writeFileSync } from "node:fs";
const command = process.argv.at(-1);
const marker = command.match(/__STATS_STATUS_\\d+__/u)[0];
let output = "", status = 0;
if (command.includes("uname -s")) output = "Linux";
else if (command.includes("uname -m")) output = "x86_64";
else if (command.includes("cat >") && command.includes("agent.json.new")) writeFileSync(process.env.STUB_STATE + "/installed.json", readFileSync(0));
else if (command.includes("agent.json")) ${options.existing ? `output = command.includes("cat ") ? ${JSON.stringify(JSON.stringify(existing))} : ""` : "status = 1"};
if (output) process.stdout.write(output + "\\n");
process.stderr.write("\\n" + marker + status + "\\n");
`);
      workspace.install("ssh", `exec '${process.execPath}' "$STUB_STATE/ssh.mjs" "$@"`);
      const host = JSON.stringify({ hostId: "h1", name: "lab", ...(options.known === null ? {} : { collection: options.known }) });
      workspace.install("curl", `case "$*" in
*POST*|*PATCH*) printf '%s\\n' "$*" >> "$STUB_STATE/requests"; cat "$STUB_STATE/registered.json"; exit 0;;
esac
n=$(cat "$STUB_STATE/receipts" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_STATE/receipts"
if [ "$n" = 1 ] && [ '${options.listed ?? options.existing}' = false ]; then echo '{"hosts":[]}'; exit 0; fi
printf '{"hosts":[%s]}\\n' "$(printf '%s' '${host}' | jaq -c --argjson n "$n" '. + {lastReceivedAtMs:$n}')"`);
      const outcome = await workspace.run("add-host.sh", options.args, {});
      const read = (name: string) => { try { return readFileSync(join(workspace.state, name), "utf8"); } catch { return null; } };
      installed = JSON.parse(read("installed.json") ?? "null") as Record<string, unknown> | null;
      requests = (read("requests") ?? "").split("\n").filter(line => line !== "").map(line => line.replace(/^.*(POST|PATCH).*--data (.*) https:.*$/u, "$1 $2"));
      return outcome;
    });
    return { result, installed: installed as Record<string, unknown> | null, requests };
  };

  const changed = await provision({ existing: true, known: null, registered: economical, args: ["lab", "root@lab", "economical"] });
  assert.equal(changed.result.code, 0, changed.result.stderr);
  assert.deepEqual(changed.requests, ['PATCH {"collection":{"profile":"economical"}}']);
  assert.deepEqual(changed.installed, { endpoint: "https://stats.17166969.xyz", hostId: "h1", tokenFile: "/etc/stats/token", includeVirtualInterfaces: true, ...settings });

  const kept = await provision({ existing: true, known: economical, registered: null, args: ["lab", "root@lab"] });
  assert.equal(kept.result.code, 0, kept.result.stderr);
  assert.deepEqual([kept.requests, kept.installed?.uploadIntervalMs], [[], 300_000]);

  const created = await provision({ existing: false, known: economical, registered: economical, args: ["lab", "root@lab", "economical"] });
  assert.equal(created.result.code, 0, created.result.stderr);
  assert.deepEqual(created.requests, ['POST {"name":"lab","collection":{"profile":"economical"}}']);
  assert.deepEqual(created.installed, { endpoint: "https://stats.17166969.xyz", hostId: "h1", tokenFile: "/etc/stats/token", ...settings });

  const older = await provision({ existing: false, known: null, registered: null, args: ["lab", "root@lab", "economical"] });
  assert.equal(older.result.code, 1);
  assert.match(older.result.stderr, /did not register the 'economical' profile/u);
  assert.equal(older.installed, null);

  const ephemeral = { profile: "ephemeral", ...settings };
  for (const [known, args] of [[ephemeral, ["lab", "root@lab"]], [economical, ["lab", "root@lab", "ephemeral"]]] as const) {
    const replacement = await provision({ existing: false, listed: true, known, registered: ephemeral, args: [...args] });
    assert.equal(replacement.result.code, 1);
    assert.match(replacement.result.stderr, /host retire --host h1/u);
    assert.deepEqual([replacement.requests, replacement.installed], [[], null]);
  }

  const reinstalled = await provision({ existing: false, listed: true, known: economical, registered: economical, args: ["lab", "root@lab"] });
  assert.equal(reinstalled.result.code, 0, reinstalled.result.stderr);
  assert.match(reinstalled.requests.join("\n"), /admin\/hosts\/h1\/rotate/u);
});
