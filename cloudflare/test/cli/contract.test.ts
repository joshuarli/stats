import assert from "node:assert/strict";
import { describe, it as test } from "node:test";
import { EXIT } from "../../src/cli/exit.ts";
import { useColour } from "../../src/cli/text.ts";
import { authorized, fakeOrigin, runCli, sendJson, TOKEN, type FakeOrigin, type Handler } from "./support.ts";

const service = (name: string) => ({ name, hostIds: [], healthUrl: null, unit: `${name}.service`, createdAtMs: 1_700_000_000_000 });

async function withOrigin(handler: Handler, body: (origin: FakeOrigin) => Promise<void>): Promise<void> {
  const origin = await fakeOrigin(handler);
  try {
    await body(origin);
  } finally {
    await origin.close();
  }
}

function document(stdout: string): Record<string, unknown> {
  return JSON.parse(stdout) as Record<string, unknown>;
}

function errorOf(stdout: string): { code: string; message: string } {
  return document(stdout)["error"] as { code: string; message: string };
}

const jsonRun = (origin: FakeOrigin, args: readonly string[], extra: Record<string, string> = {}) => runCli([...args, "--json", "--origin", origin.origin], extra);

await describe("contract", { concurrency: true }, () => {
  void test("the exit code map matches the contract", () => {
    assert.deepEqual({ ...EXIT }, { ok: 0, usage: 2, auth: 3, transport: 4, pending: 5, unchanged: 6, regressed: 7, findings: 8 });
  });

  void test("unknown options, missing selectors, and conflicting selectors exit 2", async () => {
    const cases: string[][] = [
      ["services", "--bogus"], ["services", "extra"], ["nosuch"], ["observe"], ["--json"], ["service", "inspect"], ["service", "inspect", "--service", "Bad Name"],
      ["verify", "--service", "web"], ["check", "hosts"], ["services", "--origin", "http://example.com"], ["services", "--origin", "not a url"]
    ];
    await Promise.all(cases.map(async args => {
      const run = await runCli(args, {});
      assert.equal(run.code, EXIT.usage, `${args.join(" ")}: ${run.stdout}${run.stderr}`);
      assert.notEqual(run.stderr, "", args.join(" "));
    }));
  });

  void test("a usage error in --json mode is one failure document", async () => {
  const run = await runCli(["services", "--bogus", "--json"]);
  assert.equal(run.code, EXIT.usage);
  const parsed = document(run.stdout);
  assert.equal(parsed["schema"], "statsctl/1");
  assert.equal(parsed["command"], "services");
  assert.equal((parsed["error"] as { code: string }).code, "usage");
  assert.ok(!("payload" in parsed));
  assert.match((parsed["error"] as { message: string }).message, /bogus/);
});

  void test("services returns its payload inside one statsctl/1 document", async () => {
  await withOrigin((request, response) => {
    if (!authorized(request)) return sendJson(response, {}, 401);
    sendJson(response, { services: [service("alpha"), service("stats")] });
  }, async origin => {
    const run = await jsonRun(origin, ["services"]);
    assert.equal(run.code, EXIT.ok, run.stderr);
    const parsed = document(run.stdout);
    assert.equal(parsed["schema"], "statsctl/1");
    assert.equal(parsed["command"], "services");
    assert.equal(parsed["origin"], origin.origin);
    assert.equal(typeof parsed["generatedAtMs"], "number");
    assert.deepEqual(parsed["windows"], []);
    assert.deepEqual(parsed["warnings"], []);
    const names = (parsed["payload"] as { services: { name: string }[] }).services.map(item => item.name);
    assert.deepEqual(names, ["alpha", "stats"]);
    assert.equal(origin.seen[0]?.url, "/api/v1/services");
    assert.ok(!run.stdout.includes(TOKEN) && !run.stderr.includes(TOKEN));
  });
});

void test("text mode prints a table, no escape codes, and nothing on stdout from diagnostics", async () => {
  await withOrigin((_, response) => { sendJson(response, { services: [service("stats")] }); }, async origin => {
    for (const extra of [{}, { NO_COLOR: "1" }, { NO_COLOR: "" }]) {
      const run = await runCli(["services", "--origin", origin.origin], extra);
      assert.equal(run.code, EXIT.ok);
      assert.match(run.stdout, /^service\s+hosts\s+unit/u);
      assert.match(run.stdout, /stats\s+0\s+stats\.service/u);
      assert.ok(!run.stdout.includes("\u001b"));
    }
  });
});

void test("colour is only for an interactive terminal without NO_COLOR", () => {
  assert.equal(useColour({}, true, false), true);
  assert.equal(useColour({ NO_COLOR: "1" }, true, false), false);
  assert.equal(useColour({}, false, false), false);
  assert.equal(useColour({}, true, true), false);
  assert.equal(useColour({ TERM: "dumb" }, true, false), false);
});

void test("an HTML login page, 401, 403, and a redirect are authentication failures", async () => {
  const replies: [string, Handler][] = [
    ["login_page", (_, response) => { response.writeHead(200, { "content-type": "text/html" }); response.end("<!doctype html><title>Sign in</title>"); }],
    ["login_page", (_, response) => { response.writeHead(200, { "content-type": "application/json" }); response.end("<html>Sign in</html>"); }],
    ["unauthorized", (_, response) => { response.writeHead(401).end(); }],
    ["unauthorized", (_, response) => { response.writeHead(403).end(); }],
    ["redirect", (_, response) => { response.writeHead(302, { location: "https://team.cloudflareaccess.com/login" }).end(); }]
  ];
  for (const [code, handler] of replies) {
    await withOrigin(handler, async origin => {
      const run = await jsonRun(origin, ["services"]);
      assert.equal(run.code, EXIT.auth, run.stdout);
      assert.equal(errorOf(run.stdout).code, code);
      assert.equal(origin.seen.length, 1, "auth failures are not retried");
    });
  }
});

void test("a redirect to another origin never carries the credential", async () => {
  await withOrigin((_, response) => { sendJson(response, []); }, async other => {
    await withOrigin((_, response) => { response.writeHead(307, { location: `${other.origin}/api/v1/services` }).end(); }, async origin => {
      const run = await jsonRun(origin, ["services"]);
      assert.equal(run.code, EXIT.auth);
      assert.equal(other.seen.length, 0);
      assert.equal(other.connections(), 0);
      assert.ok(!run.stdout.includes(TOKEN) && !run.stderr.includes(TOKEN));
    });
  });
});

void test("malformed JSON, a wrong shape, and an oversized body are contract failures with exit 4", async () => {
  const replies: [string, Handler][] = [
    ["malformed_json", (_, response) => { response.writeHead(200, { "content-type": "application/json" }); response.end("{not json"); }],
    ["contract", (_, response) => { sendJson(response, { services: [{ name: "stats" }] }); }],
    ["contract", (_, response) => { sendJson(response, []); }],
    ["body_too_large", (_, response) => { response.writeHead(200, { "content-type": "application/json" }); response.end(`[${" ".repeat(1024 * 1024 + 10)}]`); }],
    ["not_found", (_, response) => { response.writeHead(404).end(); }]
  ];
  for (const [code, handler] of replies) {
    await withOrigin(handler, async origin => {
      const run = await jsonRun(origin, ["services"]);
      assert.equal(run.code, EXIT.transport, run.stdout);
      assert.equal(errorOf(run.stdout).code, code);
      assert.equal(document(run.stdout)["command"], "services");
    });
  }
});

void test("failure output is exactly one document on stdout and a diagnostic on stderr", async () => {
  await withOrigin((_, response) => { response.writeHead(401).end(); }, async origin => {
    const run = await jsonRun(origin, ["services"]);
    assert.equal(run.code, EXIT.auth);
    assert.equal(run.stdout.trimEnd().split("\n").filter(line => line.startsWith('{')).length, 1);
    assert.equal(document(run.stdout)["schema"], "statsctl/1");
    assert.match(run.stderr, /statsctl:/u);
  });
});

void test("only GET network-class failures are retried, at most twice", async () => {
  let calls = 0;
  await withOrigin((_, response) => {
    calls += 1;
    if (calls <= 2) return void response.writeHead(503).end();
    sendJson(response, { services: [service("stats")] });
  }, async origin => {
    const run = await jsonRun(origin, ["services"]);
    assert.equal(run.code, EXIT.ok, run.stdout);
    assert.equal(origin.seen.length, 3);
  });
  await withOrigin((_, response) => { response.writeHead(502).end(); }, async origin => {
    const run = await jsonRun(origin, ["services"]);
    assert.equal(run.code, EXIT.transport);
    assert.equal(errorOf(run.stdout).code, "http_502");
    assert.equal(origin.seen.length, 3);
  });
});

void test("a 401 from the origin exits 3 and statsctl sends no credential or credential command", async () => {
  await withOrigin((_, response) => { response.writeHead(401).end(); }, async origin => {
    const run = await jsonRun(origin, ["services"], { STATSCTL_AUTH_COMMAND: "exit 1", STATSCTL_AUTH_HEADER: "x-access" });
    assert.equal(run.code, EXIT.auth, run.stdout);
    assert.equal(origin.seen[0]?.headers["x-access"], undefined);
    assert.equal(origin.seen[0]?.headers["cf-access-token"], undefined);
  });
});

});
