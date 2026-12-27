import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const cloudflare = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..");
const PROJECTS = [
  { id: "alpha", durableObjectNamespaces: ["ns"] },
  { id: "beta", durableObjectNamespaces: [] },
  { id: "stats", durableObjectNamespaces: [] }
];

const traceId = "1".repeat(32);
const fingerprint = "2".repeat(64);

type Failure = "http" | "json" | "empty" | "multiple" | "projects-json" | "publish" | "rollback" | "symlink" | "file" | "replace";

async function capture(id: string, failure?: Failure): Promise<string[]> {
  const scratchRoot = join(cloudflare, "..", ".work", "tmp");
  mkdirSync(scratchRoot, { recursive: true });
  const scratch = mkdtempSync(join(scratchRoot, "capture-"));
  let failing = false;
  const calls: string[] = [];
  const server = createServer((request, response) => {
    const url = new URL(request.url ?? "/", "http://127.0.0.1");
    response.setHeader("content-type", "application/json");
    if (url.pathname === "/api/v1/projects") {
      if (failing && failure === "projects-json") return void response.end(JSON.stringify(PROJECTS) + "[]");
      return void response.end(JSON.stringify(PROJECTS));
    }
    const kind = url.searchParams.get("kind");
    if (kind !== null) calls.push(kind);
    if (failing && kind === "routes") {
      if (failure === "http") { response.statusCode = 503; return void response.end('{"error":"synthetic outage"}'); }
      if (failure === "json") return void response.end("{");
      if (failure === "empty") return void response.end("");
      if (failure === "multiple") return void response.end("{}{}");
    }
    if (url.pathname.endsWith("/history") && kind !== null) return void response.end(JSON.stringify({ kind, series: [] }));
    if (url.pathname === "/api/v1/projects/stats/deployments") return void response.end('{"deployments":[]}');
    if (url.pathname === "/api/observe/stats/health") return void response.end('{"ok":true}');
    if (url.pathname === "/api/observe/stats/traces") return void response.end(JSON.stringify({ items: [{ traceId }] }));
    if (url.pathname === `/api/observe/stats/traces/${traceId}`) return void response.end(JSON.stringify({ traceId }));
    if (url.pathname === "/api/observe/stats/issues") return void response.end(JSON.stringify({ items: url.searchParams.get("state") === "open" ? [{ fingerprint }] : [] }));
    if (url.pathname === `/api/observe/stats/issues/${fingerprint}/occurrences`) return void response.end('{"items":[]}');
    response.statusCode = 404;
    response.end("{}");
  });
  try {
    await new Promise<void>(done => server.listen(0, "127.0.0.1", done));
    const address = server.address();
    if (address === null || typeof address === "string") throw new Error("no port");
    const tree = join(scratch, "cloudflare");
    const bin = join(scratch, "bin");
    mkdirSync(join(tree, "scripts"), { recursive: true });
    mkdirSync(join(tree, "test", "ui", "captures"), { recursive: true });
    mkdirSync(bin);
    for (const file of ["capture-project.sh", "api.mjs"]) copyFileSync(join(cloudflare, "scripts", file), join(tree, "scripts", file));
    symlinkSync(join(cloudflare, "src"), join(tree, "src"));
    symlinkSync(join(cloudflare, "test", "support"), join(tree, "test", "support"));
    symlinkSync(process.execPath, join(bin, "node"));
    for (const command of ["jaq"]) {
      const found = (process.env.PATH ?? "").split(":").map(directory => join(directory, command)).find(candidate => existsSync(candidate));
      if (found === undefined) throw new Error(`${command} is not on PATH`);
      symlinkSync(found, join(bin, command));
    }
    writeFileSync(join(bin, "cf"), "#!/bin/sh\necho token\n");
    chmodSync(join(bin, "cf"), 0o755);
    const mv = join(bin, "mv");
    writeFileSync(mv, '#!/bin/sh\ncase "${CAPTURE_FAIL_PUBLISH:-}:$1" in publish:*/new|rollback:*/new|rollback:*/old) exit 71 ;; esac\nexec /bin/mv "$@"\n');
    chmodSync(mv, 0o755);
    const run = async () => {
      const child = spawn("/bin/sh", [join(tree, "scripts", "capture-project.sh"), id, "1h", "6h"], {
        env: { ...process.env, PATH: `${bin}:/usr/bin:/bin`, STATS_URL: `http://127.0.0.1:${address.port}`, CAPTURE_FAIL_PUBLISH: failing ? failure ?? "" : "" },
        stdio: ["ignore", "pipe", "pipe"]
      });
      let stdout = "", stderr = "";
      child.stdout.on("data", chunk => { stdout += String(chunk); });
      child.stderr.on("data", chunk => { stderr += String(chunk); });
      const code = await new Promise<number | null>(done => child.on("close", done));
      return { code, stdout, stderr };
    };
    const first = await run();
    assert.equal(first.code, 0, first.stderr);
    const captures = join(tree, "test", "ui", "captures");
    const output = join(captures, id);
    const snapshot = (directory = output) => Object.fromEntries(readdirSync(directory).sort().map(file => [file, readFileSync(join(directory, file))]));
    const files = Object.keys(snapshot());
    for (const contents of Object.values(snapshot())) assert.doesNotThrow(() => JSON.parse(contents.toString("utf8")));
    assert.equal(readFileSync(join(output, "projects.json"), "utf8"), JSON.stringify(PROJECTS) + "\n");
    for (const file of files) {
      const match = /^(worker|routes|r2|probes|collector|durable-objects)-(1h|6h)\.json$/u.exec(file);
      if (match !== null) assert.equal(readFileSync(join(output, file), "utf8"), JSON.stringify({ kind: match[1], series: [] }) + "\n");
    }
    const provenance: unknown = JSON.parse(readFileSync(join(output, "capture.json"), "utf8"));
    assert.ok(typeof provenance === "object" && provenance !== null && "projectId" in provenance);
    assert.equal(provenance.projectId, id);
    if (failure !== undefined) {
      writeFileSync(join(output, "previous.json"), '{"snapshot":"retained"}\n');
      const previous = snapshot();
      let saved = output;
      if (failure === "symlink" || failure === "file") {
        saved = join(tree, "previous");
        renameSync(output, saved);
        if (failure === "symlink") symlinkSync(saved, output);
        else writeFileSync(output, "not a capture directory");
      }
      calls.length = 0;
      failing = true;
      const second = await run();
      if (failure === "replace") {
        assert.equal(second.code, 0, second.stderr);
        assert.match(second.stdout, /captured /u);
        assert.deepEqual(Object.keys(snapshot()), files, "a successful capture replaces all previous files");
        assert.deepEqual(readdirSync(captures), [id]);
        return files;
      }
      assert.notEqual(second.code, 0, second.stdout + second.stderr);
      assert.doesNotMatch(second.stdout, /captured /u);
      if (failure === "rollback") {
        const [transaction] = readdirSync(captures);
        assert.match(transaction ?? "", /^\.capture-beta\./u);
        assert.equal(second.code, 1);
        assert.ok(!existsSync(output));
        assert.deepEqual(snapshot(join(captures, transaction!, "old")), previous, "failed rollback retains previous capture");
        assert.match(second.stderr, /could not restore previous capture/u);
      } else {
        assert.deepEqual(snapshot(saved), previous, "a failed capture must leave every previous file byte-identical");
        assert.deepEqual(readdirSync(captures), [id], "the owned transaction should be removed after restoration");
      }
      if (failure === "http" || failure === "json" || failure === "empty" || failure === "multiple") assert.deepEqual(calls, ["worker", "routes"], "no later requests after a failed capture");
      if (failure === "http") assert.match(second.stderr, /503 .*kind=routes/u);
      if (failure === "projects-json") assert.deepEqual(calls, []);
      if (failure === "publish") assert.equal(second.code, 71);
      if (failure === "symlink" || failure === "file") {
        assert.match(second.stderr, /target is not a plain directory/u);
        assert.deepEqual(calls, []);
        if (failure === "symlink") assert.ok(lstatSync(output).isSymbolicLink());
        else assert.equal(readFileSync(output, "utf8"), "not a capture directory");
      }
    }
    return files;
  } finally {
    await new Promise(done => server.close(done));
    rmSync(scratch, { recursive: true, force: true });
  }
}

await test("a project with Durable Object namespaces is captured with its durable-objects history", async () => {
  const files = await capture("alpha");
  assert.ok(files.includes("durable-objects-1h.json"));
  assert.ok(files.includes("durable-objects-6h.json"));
  assert.ok(files.includes("routes-1h.json"));
});

await test("a project without namespaces gets no durable-objects capture", async () => {
  const files = await capture("beta");
  assert.deepEqual(files.filter(file => file.startsWith("durable-objects")), []);
  assert.ok(files.includes("routes-6h.json"));
});

await test("an HTTP failure does not replace a previous capture or continue reading", async () => {
  await capture("beta", "http");
});

await test("a malformed JSON response does not replace a previous capture", async () => {
  await capture("beta", "json");
});

await test("a failed final rename restores the previous capture", async () => {
  await capture("beta", "publish");
});


await test("an empty successful API response is not a successful capture", async () => {
  await capture("beta", "empty");
});

await test("a failed rollback retains the previous capture for recovery", async () => {
  await capture("beta", "rollback");
});

await test("capture refuses a symlink or non-directory target without touching it", async () => {
  await capture("beta", "symlink");
  await capture("beta", "file");
});

await test("Stats capture retains deployments, traces and issue occurrences", async () => {
  const files = await capture("stats");
  assert.ok(files.includes("deployments.json"));
  assert.ok(files.includes("observe-health.json"));
  assert.ok(files.includes("observe-traces.json"));
  assert.ok(files.includes(`observe-trace-${traceId}.json`));
  assert.ok(files.includes("observe-issues.json"));
  assert.ok(files.includes(`observe-occurrences-${fingerprint}.json`));
});


await test("multiple JSON values do not replace a previous capture", async () => {
  await capture("beta", "multiple");
});

await test("a successful capture still replaces the prior snapshot", async () => {
  await capture("beta", "replace");
});


await test("a multiple-value projects response fails before replacing a capture", async () => {
  await capture("beta", "projects-json");
});
