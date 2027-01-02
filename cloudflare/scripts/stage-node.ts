import { copyFileSync, cpSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import type { BuiltArtifact } from "./ensure-build.ts";

export function stageNode(artifacts: readonly BuiltArtifact[], directory: string): string {
  const node = artifacts.find(artifact => artifact.target === "node");
  const assets = artifacts.find(artifact => artifact.target === "assets");
  if (node === undefined || assets === undefined) throw new Error("staging a Node server requires the node and assets artifacts");
  const root = join(directory, "cloudflare");
  mkdirSync(join(root, "src/node"), { recursive: true });
  const entry = join(root, "src/node/main.mjs");
  copyFileSync(join(node.output, "main.mjs"), entry);
  cpSync(assets.output, join(root, ".build/assets"), { recursive: true });
  return entry;
}
