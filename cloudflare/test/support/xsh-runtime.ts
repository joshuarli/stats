import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";

const PINS = resolve(import.meta.dirname, "../../../packages/xsh-producer/tests/xsh-pins.json");
const PROGRAMS = ["xsh", "xsht"] as const;
const TARGETS: Readonly<Record<string, readonly [string, string]>> = {
  "darwin-arm64": ["aarch64-apple-darwin", "aarch64-apple-darwin"],
  "linux-arm64": ["aarch64-unknown-linux-musl", "aarch64-linux-musl"],
  "linux-x64": ["x86_64-unknown-linux-musl", "x86_64-linux-musl"]
};

interface Pin { readonly size: number; readonly sha256: string; }
interface Pins {
  readonly releases: readonly { readonly consumer: string; readonly revision: string; readonly targets: Readonly<Record<string, Readonly<Record<typeof PROGRAMS[number], Pin>>>> }[];
}
export interface XshRuntime { readonly consumer: string; readonly revision: string; readonly xsh: string; readonly xsht: string; }

function matches(bytes: Uint8Array, pin: Pin): boolean {
  return bytes.byteLength === pin.size && createHash("sha256").update(bytes).digest("hex") === pin.sha256;
}

/** The XSH releases that consumers of packages/xsh-producer pin, for this machine: verified on every use, downloaded once. */
export async function xshRuntimes(): Promise<XshRuntime[]> {
  const target = TARGETS[`${process.platform}-${process.arch}`];
  if (target === undefined) throw new Error(`no XSH release for ${process.platform} ${process.arch}`);
  const cache = join(process.env["XDG_CACHE_HOME"] ?? join(homedir(), ".cache"), "stats-xsh");
  const runtimes: XshRuntime[] = [];
  for (const { consumer, revision, targets } of (JSON.parse(readFileSync(PINS, "utf8")) as Pins).releases) {
    // xsht runs the xsh beside it, so both keep their names in one directory for each release.
    const directory = join(cache, revision);
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    for (const program of PROGRAMS) {
      const pin = targets[target[0]]![program];
      const path = join(directory, program);
      if (existsSync(path) && matches(readFileSync(path), pin)) continue;
      const url = `https://github.com/laputa-systems/xsh/releases/download/release-${revision}/${program}-release-${revision}-${target[1]}`;
      const response = await fetch(url, { signal: AbortSignal.timeout(120_000) });
      if (!response.ok) throw new Error(`${url} answered ${response.status}`);
      const bytes = new Uint8Array(await response.arrayBuffer());
      if (!matches(bytes, pin)) throw new Error(`${url} does not match its pin`);
      const staged = `${path}.${process.pid}`;
      writeFileSync(staged, bytes);
      chmodSync(staged, 0o700);
      renameSync(staged, path);
    }
    runtimes.push({ consumer, revision, xsh: join(directory, "xsh"), xsht: join(directory, "xsht") });
  }
  return runtimes;
}
