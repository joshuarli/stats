import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { join, relative, resolve } from "node:path";
import { test } from "node:test";
import { resolveConfig } from "vite";
import { SERVED_DOCS } from "../../scripts/served-docs.mjs";

const ROOT = resolve(import.meta.dirname, "../..");
const SCRATCH = resolve(ROOT, "../.work/tmp");

function files(directory: string): string[] {
  return readdirSync(directory, { withFileTypes: true, recursive: true }).filter(entry => entry.isFile()).map(entry => relative(directory, join(entry.parentPath, entry.name))).sort();
}

await test("the native release assets build without the Cloudflare plugin and carry the dashboard, docs and static files", { timeout: 60_000 }, async () => {
  const config = await resolveConfig({ configFile: join(ROOT, "vite.assets.config.ts"), root: ROOT }, "build");
  assert.deepEqual(config.plugins.filter(plugin => /cloudflare|workerd/iu.test(plugin.name)).map(plugin => plugin.name), []);

  mkdirSync(SCRATCH, { recursive: true });
  const scratch = mkdtempSync(join(SCRATCH, "native-assets-test-"));
  try {
    const output = join(scratch, "assets");
    const build = spawnSync(process.execPath, [join(ROOT, "node_modules/vite/bin/vite.js"), "build", "--config", "vite.assets.config.ts", "--outDir", output], { cwd: ROOT, encoding: "utf8", timeout: 45_000 });
    assert.equal(build.status, 0, `${build.error ?? ""}\n${build.stdout}\n${build.stderr}`);

    const built = files(output);
    for (const name of ["index.html", "llms.txt", ...SERVED_DOCS.map(doc => `docs/${doc}`)]) assert.ok(built.includes(name), `missing ${name}`);
    assert.ok(built.some(name => /^assets\/dashboard-core-[\w-]+\.js$/u.test(name)), "the dashboard-core chunk is split out");
    assert.deepEqual(built.filter(name => !/^(?:assets\/|docs\/|index\.html$|llms\.txt$)/u.test(name)), [], "only dashboard assets are emitted");
    for (const doc of SERVED_DOCS) assert.deepEqual(readFileSync(join(output, "docs", doc)), readFileSync(join(ROOT, "../docs", doc)));
    const index = readFileSync(join(output, "index.html"), "utf8");
    const referenced = [...index.matchAll(/(?:src|href)="\/(assets\/[^"]+)"/gu)].map(match => match[1]!);
    assert.ok(referenced.length > 0);
    for (const name of referenced) assert.ok(existsSync(join(output, name)), `index.html references missing ${name}`);
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
});
