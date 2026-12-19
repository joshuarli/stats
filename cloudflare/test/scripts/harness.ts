import { execFile, spawn } from "node:child_process";
import { promisify } from "node:util";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..", "..");
const scratchRoot = join(repo, ".work", "tmp");
const execFileAsync = promisify(execFile);

export const ARTIFACT = "binary";
export const WATCHDOG = "#!/bin/sh\nexit 0\n";

export type Script = "deploy-host.sh" | "add-host.sh" | "deployed-smoke.sh" | "observer/deploy.sh" | "native/recovery-deploy.sh";

export interface Outcome {
  readonly code: number | null;
  readonly signal: NodeJS.Signals | null;
  readonly stdout: string;
  readonly stderr: string;
  readonly log: string[];
  readonly leftovers: string[];
}

export interface Workspace {
  readonly bin: string;
  readonly state: string;
  readonly log: string;
  readonly tmp: string;
  readonly blocked: string;
  readonly iacRoot: string;
  install(name: string, body: string): void;
  installIac(body: string): void;
  commit(): Promise<string>;
  run(script: Script, args: readonly string[], env: Record<string, string>, whileRunning?: (blocked: string, kill: (signal: NodeJS.Signals) => void) => Promise<void>): Promise<Outcome>;
}

function findOnPath(command: string): string {
  const found = (process.env.PATH ?? "").split(":").map(directory => join(directory, command)).find(candidate => existsSync(candidate));
  if (found === undefined) throw new Error(`${command} is not on PATH`);
  return found;
}

export async function withWorkspace<T>(use: (workspace: Workspace) => Promise<T>): Promise<T> {
  mkdirSync(scratchRoot, { recursive: true });
  const scratch = mkdtempSync(join(scratchRoot, "deploy-"));
  try {
    const tree = join(scratch, "tree");
    const bin = join(scratch, "bin");
    const state = join(scratch, "state");
    const tmp = join(tree, ".work", "tmp");
    for (const directory of [join(tree, "deploy"), bin, state, tmp, join(tree, "agent", "dist"), join(tree, "agent", "contrib", "openrc"), join(tree, "agent", "contrib", "systemd")]) mkdirSync(directory, { recursive: true });
    copyFileSync(join(repo, "deploy", "hosts.json"), join(tree, "deploy", "hosts.json"));
    mkdirSync(join(tree, "deploy", "observer"), { recursive: true });
    mkdirSync(join(tree, "deploy", "native"), { recursive: true });
    copyFileSync(join(repo, "deploy", "observer", "observer.mjs"), join(tree, "deploy", "observer", "observer.mjs"));
    copyFileSync(join(repo, "deploy", "observer", "runners.mjs"), join(tree, "deploy", "observer", "runners.mjs"));
    copyFileSync(join(repo, "deploy", "observer", "stuff-content.json"), join(tree, "deploy", "observer", "stuff-content.json"));
    writeFileSync(join(tree, "deploy", "native", "stats-recovery-vm-watchdog"), WATCHDOG);
    mkdirSync(join(tree, "fixtures", "v2", "frames"), { recursive: true });
    copyFileSync(join(repo, "fixtures", "v2", "frames", "minimal.stb2"), join(tree, "fixtures", "v2", "frames", "minimal.stb2"));
    writeFileSync(join(tree, "agent", "Cargo.toml"), 'version = "9.9.9"\n');
    writeFileSync(join(tree, "agent", "dist", "stats-9.9.9-x86_64-unknown-linux-musl"), ARTIFACT);
    writeFileSync(join(tree, "agent", "contrib", "openrc", "stats"), "unit\n");
    symlinkSync(findOnPath("jaq"), join(bin, "jaq"));
    symlinkSync(findOnPath("rg"), join(bin, "rg"));
    symlinkSync(findOnPath("sha256sum"), join(bin, "sha256sum"));
    const log = join(state, "log");
    const blocked = join(state, "blocked");
    writeFileSync(log, "");
    const install = (name: string, body: string): void => {
      writeFileSync(join(bin, name), `#!/bin/sh\n${body}`);
      chmodSync(join(bin, name), 0o755);
    };
    const iacRoot = join(scratch, "iac");
    mkdirSync(join(iacRoot, "bin"), { recursive: true });
    const installIac = (body: string): void => {
      writeFileSync(join(iacRoot, "bin", "iac"), `#!/bin/sh\n${body}`);
      chmodSync(join(iacRoot, "bin", "iac"), 0o755);
    };
    const commit = async (): Promise<string> => {
      const env = { ...process.env, GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@example.test", GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@example.test", GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_SYSTEM: "/dev/null" };
      const git = async (...args: string[]): Promise<string> => (await execFileAsync("git", args, { cwd: tree, encoding: "utf8", env })).stdout.trim();
      await git("init", "-q");
      await git("add", "-A");
      await git("commit", "-q", "-m", "fixture");
      return git("rev-parse", "HEAD");
    };
    const run: Workspace["run"] = async (script, args, env, whileRunning) => {
      mkdirSync(dirname(join(tree, "deploy", script)), { recursive: true });
      copyFileSync(join(repo, "deploy", script), join(tree, "deploy", script));
      const child = spawn("/bin/sh", [join(tree, "deploy", script), ...args], { env: { ...process.env, IAC_ROOT: "", ...env, PATH: `${bin}:/usr/bin:/bin`, TMPDIR: tmp, STUB_STATE: state, STUB_LOG: log, STUB_BLOCKED: blocked }, stdio: ["ignore", "pipe", "pipe"] });
      let stdout = "";
      let stderr = "";
      child.stdout.on("data", chunk => { stdout += String(chunk); });
      child.stderr.on("data", chunk => { stderr += String(chunk); });
      const closed = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>(done => child.on("close", (code, signal) => done({ code, signal })));
      await whileRunning?.(blocked, signal => child.kill(signal));
      const { code, signal } = await closed;
      return { code, signal, stdout, stderr, log: readFileSync(log, "utf8").split("\n").filter(line => line !== ""), leftovers: readdirSync(tmp) };
    };
    return await use({ bin, state, log, tmp, blocked, iacRoot, install, installIac, commit, run });
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
}

export async function untilExists(path: string): Promise<void> {
  for (let waited = 0; !existsSync(path); waited += 20) {
    if (waited > 5000) throw new Error(`${path} never appeared`);
    await new Promise(done => setTimeout(done, 20));
  }
}

export const LOG_CALL = `printf '%s\\n' "$(basename "$0") $(printf '%s ' "$@" | tr '\\n' ' ')" >> "$STUB_LOG"\n`;
