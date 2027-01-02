import { existsSync, readdirSync } from "node:fs";
import { join, matchesGlob, resolve } from "node:path";

export const ROOT = resolve(import.meta.dirname, "..");
export const NODE_DIRECTORIES = ["binary", "ingest", "deployments", "cli", "scripts", "observe", "node", "producer", "metrics"];
export interface TestFile {
  readonly file: string;
  readonly owner: string;
  readonly runner: "node" | "vitest" | "playwright";
  readonly prerequisites: readonly string[];
  readonly optIn: boolean;
}
const SPECIAL: Readonly<Record<string, readonly [string, readonly string[], boolean?]>> = {
  "test/scripts/node-bundle.test.ts": ["node-package", ["node-bundle-in-test"]],
  "test/external/services.test.ts": ["services-external", ["TANSU_DIR", "NICEFORGE_DIR"], true]
};

export function inventory(root = ROOT): TestFile[] {
  for (const path of Object.keys(SPECIAL)) if (!existsSync(join(root, path))) throw new Error(`declared test does not exist: ${path}`);
  return readdirSync(join(root, "test"), { recursive: true, withFileTypes: true })
    .filter(entry => entry.isFile() && /(?:\.test\.(?:ts|mjs)|\.spec\.ts|\.node\.ts)$/u.test(entry.name))
    .map(entry => {
      const file = join(entry.parentPath, entry.name).slice(root.length + 1).replaceAll("\\", "/");
      const directory = file.split("/")[1]!;
      let owner: string;
      let runner: TestFile["runner"] = "node";
      let prerequisites: readonly string[] = [];
      let optIn = false;
      const special = SPECIAL[file];
      if (special !== undefined) [owner, prerequisites, optIn = false] = special;
      else if (directory === "ui") { owner = "browser"; runner = "playwright"; prerequisites = ["assets"]; optIn = true; }
      else if (!file.slice(5).includes("/")) { owner = "unit"; runner = "vitest"; }
      else if (NODE_DIRECTORIES.includes(directory)) { owner = directory; if (directory === "cli") prerequisites = ["assets"]; }
      else if (directory === "node-e2e") { owner = directory; prerequisites = ["assets", "node", "agent-debug"]; optIn = true; }
      else throw new Error(`unowned test: ${file}; declare its execution route in scripts/test-suites.mjs`);
      return { file, owner, runner, prerequisites, optIn };
    }).sort((a, b) => a.file.localeCompare(b.file));
}

export function selectTests(all: readonly TestFile[], { files = [], suites = [] }: { readonly files?: readonly string[] | undefined; readonly suites?: readonly string[] | undefined } = {}): TestFile[] {
  const matches = (entry: TestFile, selector: string) => entry.file === selector || entry.file.startsWith(`${selector.replace(/\/$/u, "")}/`) || matchesGlob(entry.file, selector);
  for (const file of files) if (!all.some(entry => matches(entry, file))) throw new Error(`unmatched test selector: ${file}`);
  for (const suite of suites) if (!all.some(entry => entry.owner === suite)) throw new Error(`unknown suite: ${suite}`);
  const selected = all.filter(entry => (files.length === 0 || files.some(file => matches(entry, file))) && (suites.length === 0 || suites.includes(entry.owner)) && (files.length > 0 || suites.length > 0 || !entry.optIn));
  if (selected.length === 0 && (files.length > 0 || suites.length > 0)) throw new Error("test selectors match no files");
  return selected;
}
