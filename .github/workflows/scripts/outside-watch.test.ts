import assert from "node:assert/strict";
import { test } from "node:test";
import { outsideWatch, type Octokit } from "./outside-watch.ts";

async function run(answer: (host: string, attempt: number) => Response, open: number | null = null) {
  const calls: string[] = [];
  const seen = new Map<string, number>();
  let title = "";
  let body = "";
  const github: Octokit = { rest: { issues: {
    listForRepo: async () => ({ data: open === null ? [] : [{ number: open }] }),
    create: async params => { calls.push("create"); title = params.title; body = params.body; return { data: { number: 9 } }; },
    createComment: async () => { calls.push("comment"); },
    update: async params => { calls.push(params.state); },
  } } };
  const get = (async (url: string) => {
    const host = new URL(url).hostname.split(".")[0]!;
    const attempt = (seen.get(host) ?? 0) + 1;
    seen.set(host, attempt);
    return answer(host, attempt);
  }) as typeof fetch;
  let failed = false;
  await outsideWatch({ github, core: { info: () => {}, setFailed: () => { failed = true; } }, repo: { owner: "o", repo: "r" }, runUrl: "run", get, pauseMs: 0 });
  return { calls, failed, title, body, seen };
}

const healthy = () => new Response("{}");
const down = (...hosts: string[]) => (host: string) => hosts.includes(host) ? new Response("", { status: 503 }) : healthy();

test("a healthy round touches no issue", async () => {
  const result = await run(healthy);
  assert.deepEqual([result.calls, result.failed], [[], false]);
});

test("an outage opens one issue that names the failing endpoints, and fails the run", async () => {
  const result = await run(down("npm", "oci"));
  assert.deepEqual([result.calls, result.failed], [["create"], true]);
  assert.equal(result.title, "Threadripper does not answer: npm, oci");
  assert.match(result.body, /npm: HTTP 503/);
  assert.equal(result.seen.get("npm"), 3);
  assert.equal(result.seen.get("crates"), 1);
});

test("a continuing outage adds nothing", async () => {
  const result = await run(down("npm"), 7);
  assert.deepEqual([result.calls, result.failed], [[], false]);
});

test("recovery closes the issue", async () => {
  const result = await run(healthy, 7);
  assert.deepEqual([result.calls, result.failed], [["comment", "closed"], false]);
});

test("one failed attempt is not an outage", async () => {
  const result = await run((host, attempt) => host === "crates" && attempt === 1 ? new Response("", { status: 502 }) : healthy());
  assert.deepEqual([result.calls, result.failed], [[], false]);
});

test("a 200 that is not a catalog is an outage", async () => {
  const result = await run(host => host === "pypi" ? new Response("<html>") : healthy());
  assert.equal(result.title, "Threadripper does not answer: pypi");
});

test("a replica answer is an outage of the origin", async () => {
  const result = await run(() => new Response("{}", { headers: { "x-stuff-served-by": "replica" } }));
  assert.deepEqual([result.calls, result.failed], [["create"], true]);
  assert.match(result.body, /answered from the replica/);
});
