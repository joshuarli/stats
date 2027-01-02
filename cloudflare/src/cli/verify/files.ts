import { closeSync, fstatSync, openSync, readFileSync } from "node:fs";
import { CommandError, EXIT, usageError } from "../exit.ts";
import { resolveInvocationPath } from "../paths.ts";
import { MAX_POLICY_BYTES, parseServicePolicyText, PolicyError, type ServicePolicy } from "./policy.ts";

function readCapped(file: string, limit: number, what: string): string {
  const path = resolveInvocationPath(file);
  let descriptor: number;
  try {
    descriptor = openSync(path, "r");
  } catch {
    throw usageError(`cannot open the ${what} ${path}`);
  }
  try {
    const stat = fstatSync(descriptor);
    if (!stat.isFile() || stat.size > limit) throw usageError(`the ${what} ${path} must be a regular file of at most ${limit} bytes`);
    return readFileSync(descriptor, "utf8");
  } finally {
    closeSync(descriptor);
  }
}

export function readServicePolicyFile(file: string): ServicePolicy {
  const text = readCapped(file, MAX_POLICY_BYTES, "policy file");
  try {
    return parseServicePolicyText(text);
  } catch (error) {
    if (error instanceof PolicyError) throw new CommandError(EXIT.usage, "policy_invalid", `${resolveInvocationPath(file)}: ${error.message}`);
    throw error;
  }
}
