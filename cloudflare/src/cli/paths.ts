import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const CLI_DIRECTORY = dirname(fileURLToPath(import.meta.url));

/** The directory the caller ran `pnpm --dir cloudflare statsctl` from, which relative file arguments mean. */
export function resolveInvocationPath(file: string): string {
  return resolve(process.env["INIT_CWD"] ?? process.cwd(), file);
}
