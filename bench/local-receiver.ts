import type { AddressInfo } from "node:net";
import { identityProxy, startNode } from "../cloudflare/test/cli/node-server.ts";

const { child, port } = await startNode(process.argv[2]!);
const proxy = await identityProxy(port, []);
console.log(`http://localhost:${(proxy.address() as AddressInfo).port} ${child.pid}`);
process.once("SIGTERM", () => child.kill("SIGTERM"));
child.once("exit", code => process.exit(code ?? 1));
