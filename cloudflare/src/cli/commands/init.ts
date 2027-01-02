import { usageError } from "../exit.ts";
import { defineCommand } from "../registry.ts";
import { PROJECT_ID } from "./deployments.ts";

export const PRODUCER_VERSION = "0.4.0";
export const XSH_PRODUCER_VERSION = "0.1.0";
const LANGUAGES = ["typescript", "rust", "xsh"] as const;
const WORKLOADS = ["long-lived", "short-lived", "worker"] as const;
type Language = typeof LANGUAGES[number];
type PackageLanguage = Exclude<Language, "xsh">;
type Workload = typeof WORKLOADS[number];

export interface InitStep {
  readonly id: "register" | "install" | "configure" | "verify-locally" | "deploy" | "verify";
  readonly title: string;
  /** True when running the step's commands changes state somewhere. This command never runs them. */
  readonly mutates: boolean;
  readonly commands: readonly string[];
  readonly snippet: string | null;
  readonly note: string;
}

export interface InitPayload {
  readonly service: string;
  readonly language: Language;
  readonly workload: Workload;
  readonly producerVersion: string;
  readonly frames: boolean;
  readonly steps: readonly InitStep[];
}

const CRED = (service: string): string => `.work/credentials/${service}.json`;

function configuration(service: string, language: PackageLanguage, frames: boolean): string {
  if (language === "typescript") {
    return [
      'import { createProducer } from "@stats/producer";',
      "const producer = createProducer({",
      `  endpoint: process.env.STATS_ENDPOINT, service: "${service}", release: process.env.RELEASE ?? "dev",`,
      "  token: () => process.env.STATS_INGEST_TOKEN!,",
      ...(frames ? ["  frames: true,", '  // sample: { "OPERATION": 0.1 },  // only a high-rate routine success operation; no universal default'] : []),
      "});",
      'producer.record({ operation: "OPERATION", outcome: "ok", durationMs, work: {} });',
      'producer.record({ operation: "OPERATION", outcome: "error", durationMs, errorCode: "closed.set.code" });',
      "await producer.shutdown(); // before exit: flushes events and sends the final frame"
    ].join("\n");
  }
  return [
    "use stats_producer::{OperationEvent, Producer, ProducerConfig};",
    `let mut config = ProducerConfig::new(endpoint, "${service}", ingest_token, release);`,
    ...(frames ? ["config.frames = true;", '// config.sample.insert("OPERATION".to_owned(), 0.1); // only a high-rate routine success operation; no universal default'] : []),
    "let producer = Producer::new(config)?;",
    'producer.record(OperationEvent::new("OPERATION", "ok", duration_ms));',
    'let mut failed = OperationEvent::new("OPERATION", "error", duration_ms); failed.error_code = Some("closed.set.code".to_owned());',
    "producer.record(failed);",
    "producer.shutdown()?; // before exit: flushes events and sends the final frame"
  ].join("\n");
}

function xshProgram(service: string): string {
  return [
    "use stats_producer",
    "",
    `let config = stats_producer.load(fp"{env.get("HOME")?}/.config/${service}/stats.json")?`,
    "if config != null {",
    "  let ended_ms = time.now()",
    "  let finished = stats_producer.Operation(",
    '    id: stats_producer.event_id(config, "DURABLE_ID"), ended_ms:, name: "OPERATION", outcome: "failed",',
    '    duration_ms: 1200, work: {}, release: "RELEASE", error_code: "closed.set.code",  # error_code: null when outcome is "ok"',
    "  )",
    "  let event = stats_producer.build(config, finished, ended_ms)?",
    "  # Store event.id and event.json durably here, then send, and settle the event by the answer.",
    "  for batch in stats_producer.batches([event])? {",
    "    match stats_producer.send(config, batch, deadline: 5s) {",
    '      stats_producer.Acknowledged(stored) => print f"{stored.accepted} new, {stored.duplicate} known"',
    '      else => eprint "not acknowledged: see the table of answers in the README"',
    "    }",
    "  }",
    "}"
  ].join("\n");
}

function xshSteps(service: string): InitPayload {
  const directory = `~/.config/${service}`;
  return {
    service, language: "xsh", workload: "short-lived", producerVersion: XSH_PRODUCER_VERSION, frames: false,
    steps: [
      {
        id: "register", title: "Register the service as finite", mutates: true,
        commands: [
          "statsctl services usage --json   # payload.hosts[].hostId names the hosts a service can run on",
          `statsctl service create --name ${service} --lifecycle finite --host HOST_ID --credential-file ${CRED(service)}`
        ],
        snippet: null,
        note: "Writes both tokens to a new mode-0600 file and prints neither; the file is the only copy. A finite service runs to an end, so it needs no health URL and never reads as silent."
      },
      {
        id: "install", title: `Copy and pin stats-xsh v${XSH_PRODUCER_VERSION}`, mutates: true,
        commands: [
          'revision=$(git -C "$STATS" rev-parse HEAD)',
          'git -C "$STATS" show "$revision:packages/xsh-producer/stats_producer.xsh" > lib/stats_producer.xsh',
          "digest=$(sha256sum < lib/stats_producer.xsh)",
          "printf '%s %s\\n' \"$revision\" \"${digest%% *}\" > lib/stats_producer.lock"
        ],
        snippet: null,
        note: "Run in the program's repository, with STATS the path of a Stats checkout on master. No registry has this producer. Add the test in packages/xsh-producer/README.md#copy-it-into-a-consumer, which fails when the copy is edited."
      },
      {
        id: "configure", title: "Write the private configuration and send finished operations", mutates: true,
        commands: [
          "umask 077",
          `mkdir -p ${directory}`,
          `jaq -r .ingestToken ${CRED(service)} > ${directory}/stats-token`,
          `printf '{"endpoint": "%s", "service": "%s", "host": "%s", "token_file": "%s"}\\n' https://stats.17166969.xyz ${service} HOST_ID ${directory}/stats-token > ${directory}/stats.json`
        ],
        snippet: xshProgram(service),
        note: "Both files must be closed to other users. Without stats.json the program sends nothing. DURABLE_ID is the operation's own lasting id, so that sending it twice counts once. The module keeps no queue and never retries: packages/xsh-producer/README.md says what each answer means. Operation, outcome and error codes are low-cardinality fixed labels; never a message, path or user text."
      },
      {
        id: "verify-locally", title: "Verify against the local stack", mutates: false,
        commands: [
          "node --experimental-strip-types cloudflare/test/support/local-node.ts --state .work/tmp/local-stats   # prints statsUrl, ingestOrigin, hostId",
          "export STATS_URL=STATS_URL_FROM_ABOVE STATSCTL_TARGET=node",
          `statsctl service create --name ${service} --lifecycle finite --host LOCAL_HOST_ID --credential-file .work/tmp/${service}.json`,
          "# run the program with a second configuration that names ingestOrigin, LOCAL_HOST_ID and this token, then wait for the next whole minute",
          `statsctl observe application --service ${service} --by outcome --window 1h --json`
        ],
        snippet: null,
        note: "Loopback only. A read covers whole minutes, so events from the current minute appear after it ends. Run the program twice with one DURABLE_ID: the count must not change."
      },
      {
        id: "verify", title: "Verify in production", mutates: false,
        commands: [
          `statsctl service check --service ${service} --json`,
          `statsctl observe application --service ${service} --by outcome --window 1h --json`
        ],
        snippet: null,
        note: "A finite service needs no deploy marker. Stats counts the events it received, not the work that ran: only the program's own record can say what was not sent."
      }
    ]
  };
}

export function initSteps(service: string, language: Language, workload: Workload): InitPayload {
  if (language === "xsh") return xshSteps(service);
  const frames = workload !== "worker";
  const workloadNote = {
    "long-lived": "Frames on. Set sample only for the one or two operations that dominate event volume; leave the rest unsampled.",
    "short-lived": "Frames on; shutdown must run, because it sends the final frame. Leave sampling off unless one operation's event volume demands it.",
    worker: "Frames stay off: a Worker isolate is a separate producer lifetime and interval frames are not qualified for isolates. Use createBindingProducer with a service binding and keep flush alive through waitUntil."
  }[workload];
  return {
    service, language, workload, producerVersion: PRODUCER_VERSION, frames,
    steps: [
      {
        id: "register", title: "Register the service", mutates: true,
        commands: [
          "statsctl services usage --json   # payload.hosts[].hostId names the hosts a service can run on",
          `statsctl service create --name ${service} --host HOST_ID --health-url HEALTH_URL --credential-file ${CRED(service)}`
        ],
        snippet: null,
        note: "Writes both tokens to a new mode-0600 file and prints neither; the file is the only copy. The service must answer HEALTH_URL as docs/integration.md#4-health-semantics requires; work that runs to an end registers with --lifecycle finite and needs no --health-url. Supply the ingest token to the service through its own secret path, never argv."
      },
      {
        id: "install", title: `Add the v${PRODUCER_VERSION} producer`, mutates: true,
        commands: [language === "typescript" ? `pnpm add @stats/producer@${PRODUCER_VERSION}` : `cargo add stats-producer@${PRODUCER_VERSION} --registry mycrates`],
        snippet: null,
        note: `Run in the service's repository. docs/integration.md#producer-versions lists what the registries serve; the source is packages/${language === "typescript" ? "producer" : "stats-producer"} here.`
      },
      {
        id: "configure", title: "Configure and record operations", mutates: false,
        commands: [], snippet: configuration(service, language, frames),
        note: `${workloadNote} Operation, outcome and error codes are low-cardinality fixed labels; never a message, path or user text. Release must identify the deployed artifact.`
      },
      {
        id: "verify-locally", title: "Verify against the local stack", mutates: false,
        commands: [
          "node --experimental-strip-types cloudflare/test/support/local-node.ts --state .work/tmp/local-stats   # prints statsUrl, ingestOrigin, hostId, healthUrl",
          "export STATS_URL=STATS_URL_FROM_ABOVE STATSCTL_TARGET=node",
          `statsctl service create --name ${service} --host LOCAL_HOST_ID --health-url LOCAL_HEALTH_URL?service=${service} --credential-file .work/tmp/${service}.json`,
          "# run the service with its endpoint set to ingestOrigin, then wait for the next whole minute",
          `statsctl observe application --service ${service} --window 1h --json`
        ],
        snippet: null,
        note: "Loopback only. A read covers whole minutes, so events from the current minute appear after it ends. Check payload.source, payload.operations and payload.frames before trusting a count."
      },
      {
        id: "deploy", title: "Deploy through the service's own authorized workflow", mutates: true,
        commands: [`statsctl deploy mark --service ${service} --version RELEASE --token-file ${CRED(service)}`],
        snippet: null,
        note: "statsctl does not deploy. Record the marker only when the service's own workflow has deployed RELEASE."
      },
      {
        id: "verify", title: "Verify the deployed service", mutates: false,
        commands: [
          `statsctl service check --service ${service} --json`,
          `statsctl observe application --service ${service} --window 1h --json`,
          `statsctl verify --service ${service} --deployment latest --policy POLICY.json --json`
        ],
        snippet: null,
        note: "Exit 5 is pending or insufficient data, never a pass. Absence of events is not absence of faults: confirm payload.frames coverage and the producer's own stats()."
      }
    ]
  };
}

function oneOf<T extends string>(name: string, value: string | undefined, allowed: readonly T[], fallback: T | undefined): T {
  const chosen = value ?? fallback;
  const found = allowed.find(item => item === chosen);
  if (found === undefined) throw usageError(`--${name} must be one of ${allowed.join(", ")}`);
  return found;
}

export const initCommand = defineCommand<InitPayload>({
  name: "init",
  summary: "print the steps to instrument a named service; changes nothing",
  description: [
    "Prints the registration command, how to add the producer, a minimal producer configuration, the local verification commands, the deploy marker for a deployed service and the last checks, for one service and language.",
    "It makes no request and writes no file; every command it prints is for you to review and run. The producer version, frames and sampling advice follow the workload."
  ],
  access: "read",
  targets: ["orange", "node"],
  options: {
    service: { type: "string", placeholder: "NAME", required: true, description: "service name: 1-32 lowercase letters, digits, or hyphens, starting with a letter" },
    language: { type: "string", placeholder: "typescript|rust|xsh", required: true, description: "the service's language" },
    workload: { type: "string", placeholder: "long-lived|short-lived|worker", description: "long-lived process, short-lived job, or Cloudflare Worker isolate (default: long-lived; short-lived for xsh, which fits nothing else)" }
  },
  examples: ["statsctl init --service shop --language typescript", "statsctl init --service shop --language rust --workload short-lived --json", "statsctl init --service nightly-build --language xsh"],
  limitations: ["Placeholders in capitals (HOST_ID, HEALTH_URL, RELEASE, POLICY.json) are yours to fill.", "It does not inspect the service or check that the name is free; the registration step reports a taken name."],
  async run(context) {
    const service = context.option("service");
    if (service === undefined || !PROJECT_ID.test(service)) throw usageError("--service must be 1-32 lowercase letters, digits, or hyphens, starting with a letter");
    const language = oneOf("language", context.option("language"), LANGUAGES, undefined);
    const workload = oneOf("workload", context.option("workload"), WORKLOADS, language === "xsh" ? "short-lived" : "long-lived");
    if (language === "xsh" && workload !== "short-lived") throw usageError(`--workload ${workload} does not fit the XSH producer: it sends finished operations, without the interval frames that show a running service is alive. Use --workload short-lived, or the TypeScript or Rust producer`);
    if (workload === "worker" && language !== "typescript") throw usageError("--workload worker is for the TypeScript producer; the Rust producer has no Worker form");
    return { payload: initSteps(service, language, workload) };
  },
  render(payload) {
    return [
      `init ${payload.service}: ${payload.language}, ${payload.workload}, producer ${payload.producerVersion}, frames ${payload.frames ? "on" : "off"}`,
      ...payload.steps.flatMap((step, index) => [
        "",
        `${index + 1}. ${step.title}${step.mutates ? " (changes state)" : ""}`,
        ...step.commands.map(command => `   ${command}`),
        ...(step.snippet === null ? [] : step.snippet.split("\n").map(line => `   ${line}`)),
        `   ${step.note}`
      ])
    ];
  }
});
