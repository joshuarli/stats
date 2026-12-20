// A reference producer for local onboarding: sends events and interval frames for one service.
// Usage: node --experimental-strip-types test/support/example-producer.ts --service NAME \
//   --credential-file FILE --endpoint ORIGIN [--release R] [--ok N] [--fail N]   (run from cloudflare/)
// The ingest token is read from the credential file and never printed.
import { readFileSync } from "node:fs";
import { parseArgs } from "node:util";
import { createProducer, type ProducerStats } from "../../../packages/producer/src/index.ts";

export interface ExampleOptions {
  readonly service: string;
  readonly credentialFile: string;
  readonly endpoint: string;
  readonly release: string;
  readonly ok: number;
  readonly fail: number;
  /** Shifts the producer's clock into the past so a test can read the minutes it wrote without waiting for them to end. */
  readonly clockOffsetMs?: number;
}

/** One long-lived-service shape: frames on, detail sampling for the one repetitive success operation. */
export async function runExampleProducer(options: ExampleOptions): Promise<ProducerStats> {
  const credential = JSON.parse(readFileSync(options.credentialFile, "utf8")) as { ingestToken: string };
  const producer = createProducer({
    endpoint: options.endpoint,
    service: options.service,
    token: () => credential.ingestToken,
    release: options.release,
    frames: true,
    sample: { "cart.view": 0.1 },
    ...(options.clockOffsetMs === undefined ? {} : { now: () => Date.now() - options.clockOffsetMs! })
  });
  for (let index = 0; index < options.ok; index += 1) producer.record({ operation: "cart.view", outcome: "ok", durationMs: 3 + (index % 5), work: { items: 1 + (index % 3) } });
  for (let index = 0; index < Math.min(options.ok, 5); index += 1) producer.record({ operation: "checkout", outcome: "ok", durationMs: 40 + index, work: { bytes: 512 } });
  for (let index = 0; index < options.fail; index += 1) producer.record({ operation: "checkout", outcome: "error", durationMs: 90, errorCode: "payment.declined" });
  await producer.shutdown();
  return producer.stats();
}

if (import.meta.main) {
  const { values } = parseArgs({
    options: { service: { type: "string" }, "credential-file": { type: "string" }, endpoint: { type: "string" }, release: { type: "string", default: "local1" }, ok: { type: "string", default: "50" }, fail: { type: "string", default: "3" } },
    strict: true
  });
  if (values.service === undefined || values["credential-file"] === undefined || values.endpoint === undefined) throw new Error("usage: example-producer.ts --service NAME --credential-file FILE --endpoint ORIGIN");
  const stats = await runExampleProducer({ service: values.service, credentialFile: values["credential-file"], endpoint: values.endpoint, release: values.release, ok: Number(values.ok), fail: Number(values.fail) });
  console.log(JSON.stringify(stats));
}
