import { realpathSync } from "node:fs";
import { main } from "./run.ts";

export { main };

// Importing this module (the observer runs `check hosts` in-process) must not start the CLI.
function isEntry(): boolean {
  const entry = process.argv[1];
  if (entry === undefined) return false;
  try {
    return realpathSync(entry) === realpathSync(import.meta.filename);
  } catch {
    return false;
  }
}

if (isEntry()) {
  const controller = new AbortController();
  process.once("SIGINT", () => controller.abort());
  process.once("SIGTERM", () => controller.abort());

  process.exitCode = await main(process.argv.slice(2), {
    env: process.env,
    signal: controller.signal,
    io: {
      stdout: text => void process.stdout.write(text),
      stderr: text => void process.stderr.write(text),
      isTty: process.stdout.isTTY === true
    }
  });
}
