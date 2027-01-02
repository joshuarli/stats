##! The init command's onboarding steps for one service, language and workload.
use outcome
use remote

const PRODUCER_VERSION = "0.4.0"
const XSH_PRODUCER_VERSION = "0.1.0"

pure credentials_path(service: Str) -> Str {
  f".work/credentials/{service}.json"
}

pure configuration(service: Str, language: Str, frames: Bool) -> Str {
  if language == "typescript" {
    var lines: List[Str] = [
      "import { createProducer } from \"@stats/producer\";",
      "const producer = createProducer({",
      "  endpoint: process.env.STATS_ENDPOINT, service: \"" + service + "\", release: process.env.RELEASE ?? \"dev\",",
      "  token: () => process.env.STATS_INGEST_TOKEN!,",
    ]
    if frames {
      lines += [
        "  frames: true,",
        "  // sample: { \"OPERATION\": 0.1 },  // only a high-rate routine success operation; no universal default",
      ]
    }
    lines += [
      "});",
      "producer.record({ operation: \"OPERATION\", outcome: \"ok\", durationMs, work: {} });",
      "producer.record({ operation: \"OPERATION\", outcome: \"error\", durationMs, errorCode: \"closed.set.code\" });",
      "await producer.shutdown(); // before exit: flushes events and sends the final frame",
    ]
    return lines.join("\n")
  }
  var lines: List[Str] = [
    "use stats_producer::{OperationEvent, Producer, ProducerConfig};",
    "let mut config = ProducerConfig::new(endpoint, \"" + service + "\", ingest_token, release);",
  ]
  if frames {
    lines += [
      "config.frames = true;",
      "// config.sample.insert(\"OPERATION\".to_owned(), 0.1); // only a high-rate routine success operation; no universal default",
    ]
  }
  lines += [
    "let producer = Producer::new(config)?;",
    "producer.record(OperationEvent::new(\"OPERATION\", \"ok\", duration_ms));",
    "let mut failed = OperationEvent::new(\"OPERATION\", \"error\", duration_ms); failed.error_code = Some(\"closed.set.code\".to_owned());",
    "producer.record(failed);",
    "producer.shutdown()?; // before exit: flushes events and sends the final frame",
  ]
  lines.join("\n")
}

pure xsh_program(service: Str) -> Str {
  [
    "use stats_producer",
    "",
    "let config = stats_producer.load(fp\"{env.get(\"HOME\")?}/.config/" + service + "/stats.json\")?",
    "if config != null {",
    "  let ended_ms = time.now()",
    "  let finished = stats_producer.Operation(",
    "    id: stats_producer.event_id(config, \"DURABLE_ID\"), ended_ms:, name: \"OPERATION\", outcome: \"failed\",",
    "    duration_ms: 1200, work: {}, release: \"RELEASE\", error_code: \"closed.set.code\",  # error_code: null when outcome is \"ok\"",
    "  )",
    "  let event = stats_producer.build(config, finished, ended_ms)?",
    "  # Store event.id and event.json durably here, then send, and settle the event by the answer.",
    "  for batch in stats_producer.batches([event])? {",
    "    match stats_producer.send(config, batch, deadline: 5s) {",
    "      stats_producer.Acknowledged(stored) => print f\"{stored.accepted} new, {stored.duplicate} known\"",
    "      else => eprint \"not acknowledged: see the table of answers in the README\"",
    "    }",
    "  }",
    "}",
  ].join("\n")
}

pure step(id: Str, title: Str, mutates: Bool, commands: List[Str], snippet: Str?, note: Str) -> Map[Any] {
  {id: id, title: title, mutates: mutates, commands: commands, snippet: snippet, note: note}
}

pure xsh_steps(service: Str) -> Map[Any] {
  let directory = f"~/.config/{service}"
  let steps: List[Map[Any]] = [
    step("register", "Register the service as finite", true, [
      "statsctl services usage --json   # payload.hosts[].hostId names the hosts a service can run on",
      f"statsctl service create --name {service} --lifecycle finite --host HOST_ID --credential-file {credentials_path(service)}",
    ], null, "Writes both tokens to a new mode-0600 file and prints neither; the file is the only copy. A finite service runs to an end, so it needs no health URL and never reads as silent."),
    step("install", f"Copy and pin stats-xsh v{XSH_PRODUCER_VERSION}", true, [
      r"""revision=$(git -C "$STATS" rev-parse HEAD)""",
      r"""git -C "$STATS" show "$revision:packages/xsh-producer/stats_producer.xsh" > lib/stats_producer.xsh""",
      r"""digest=$(sha256sum < lib/stats_producer.xsh)""",
      r"""printf '%s %s\n' "$revision" "${digest%% *}" > lib/stats_producer.lock""",
    ], null, "Run in the program's repository, with STATS the path of a Stats checkout on master. No registry has this producer. Add the test in packages/xsh-producer/README.md#copy-it-into-a-consumer, which fails when the copy is edited."),
    step("configure", "Write the private configuration and send finished operations", true, [
      "umask 077",
      f"mkdir -p {directory}",
      f"jaq -r .ingestToken {credentials_path(service)} > {directory}/stats-token",
      f"printf '{{\"endpoint\": \"%s\", \"service\": \"%s\", \"host\": \"%s\", \"token_file\": \"%s\"}}\\n' https://stats.17166969.xyz {service} HOST_ID {directory}/stats-token > {directory}/stats.json",
    ], xsh_program(service), "Both files must be closed to other users. Without stats.json the program sends nothing. DURABLE_ID is the operation's own lasting id, so that sending it twice counts once. The module keeps no queue and never retries: packages/xsh-producer/README.md says what each answer means. Operation, outcome and error codes are low-cardinality fixed labels; never a message, path or user text."),
    step("verify-locally", "Verify against the local stack", false, [
      "node --experimental-strip-types cloudflare/test/support/local-node.ts --state .work/tmp/local-stats   # prints statsUrl, ingestOrigin, hostId",
      "export STATS_URL=STATS_URL_FROM_ABOVE STATSCTL_TARGET=node",
      f"statsctl service create --name {service} --lifecycle finite --host LOCAL_HOST_ID --credential-file .work/tmp/{service}.json",
      "# run the program with a second configuration that names ingestOrigin, LOCAL_HOST_ID and this token, then wait for the next whole minute",
      f"statsctl observe application --service {service} --by outcome --window 1h --json",
    ], null, "Loopback only. A read covers whole minutes, so events from the current minute appear after it ends. Run the program twice with one DURABLE_ID: the count must not change."),
    step("verify", "Verify in production", false, [
      f"statsctl service check --service {service} --json",
      f"statsctl observe application --service {service} --by outcome --window 1h --json",
    ], null, "A finite service needs no deploy marker. Stats counts the events it received, not the work that ran: only the program's own record can say what was not sent."),
  ]
  {service: service, language: "xsh", workload: "short-lived", producerVersion: XSH_PRODUCER_VERSION, frames: false, steps: steps}
}

pure package_steps(service: Str, language: Str, workload: Str) -> Map[Any] {
  let frames = workload != "worker"
  let workload_note = match workload {
    "long-lived" => "Frames on. Set sample only for the one or two operations that dominate event volume; leave the rest unsampled.",
    "short-lived" => "Frames on; shutdown must run, because it sends the final frame. Leave sampling off unless one operation's event volume demands it.",
    else => "Frames stay off: a Worker isolate is a separate producer lifetime and interval frames are not qualified for isolates. Use createBindingProducer with a service binding and keep flush alive through waitUntil.",
  }
  let install = if language == "typescript" { f"pnpm add @stats/producer@{PRODUCER_VERSION}" } else { f"cargo add stats-producer@{PRODUCER_VERSION} --registry mycrates" }
  let source = if language == "typescript" { "producer" } else { "stats-producer" }
  let steps: List[Map[Any]] = [
    step("register", "Register the service", true, [
      "statsctl services usage --json   # payload.hosts[].hostId names the hosts a service can run on",
      f"statsctl service create --name {service} --host HOST_ID --health-url HEALTH_URL --credential-file {credentials_path(service)}",
    ], null, "Writes both tokens to a new mode-0600 file and prints neither; the file is the only copy. The service must answer HEALTH_URL as docs/integration.md#4-health-semantics requires; work that runs to an end registers with --lifecycle finite and needs no --health-url. Supply the ingest token to the service through its own secret path, never argv."),
    step("install", f"Add the v{PRODUCER_VERSION} producer", true, [install], null, f"Run in the service's repository. docs/integration.md#producer-versions lists what the registries serve; the source is packages/{source} here."),
    step("configure", "Configure and record operations", false, [], configuration(service, language, frames), workload_note + " Operation, outcome and error codes are low-cardinality fixed labels; never a message, path or user text. Release must identify the deployed artifact."),
    step("verify-locally", "Verify against the local stack", false, [
      "node --experimental-strip-types cloudflare/test/support/local-node.ts --state .work/tmp/local-stats   # prints statsUrl, ingestOrigin, hostId, healthUrl",
      "export STATS_URL=STATS_URL_FROM_ABOVE STATSCTL_TARGET=node",
      f"statsctl service create --name {service} --host LOCAL_HOST_ID --health-url LOCAL_HEALTH_URL?service={service} --credential-file .work/tmp/{service}.json",
      "# run the service with its endpoint set to ingestOrigin, then wait for the next whole minute",
      f"statsctl observe application --service {service} --window 1h --json",
    ], null, "Loopback only. A read covers whole minutes, so events from the current minute appear after it ends. Check payload.source, payload.operations and payload.frames before trusting a count."),
    step("deploy", "Deploy through the service's own authorized workflow", true, [
      f"statsctl deploy mark --service {service} --version RELEASE --token-file {credentials_path(service)}",
    ], null, "statsctl does not deploy. Record the marker only when the service's own workflow has deployed RELEASE."),
    step("verify", "Verify the deployed service", false, [
      f"statsctl service check --service {service} --json",
      f"statsctl observe application --service {service} --window 1h --json",
      f"statsctl verify --service {service} --deployment latest --policy POLICY.json --json",
    ], null, "Exit 5 is pending or insufficient data, never a pass. Absence of events is not absence of faults: confirm payload.frames coverage and the producer's own stats()."),
  ]
  {service: service, language: language, workload: workload, producerVersion: PRODUCER_VERSION, frames: frames, steps: steps}
}

pure one_of(name: Str, value: Str?, allowed: List[Str], fallback: Str?) -> Result[Str, Error] {
  let chosen = value ?? fallback ?? ""
  if chosen in allowed { return Ok(chosen) }
  let joined = allowed.join(", ")
  Err(remote.usage(f"--{name} must be one of {joined}"))
}

## Run the init command and render the onboarding steps.
export proc execute(context: outcome.Context) -> Result[outcome.Outcome, Error] {
  let service = outcome.option(context, "service") ?? ""
  if !rx"^[a-z][a-z0-9-]{0,31}$".matches(service) {
    return Err(remote.usage("--service must be 1-32 lowercase letters, digits, or hyphens, starting with a letter"))
  }
  let language = one_of("language", outcome.option(context, "language"), ["typescript", "rust", "xsh"], null)?
  let fallback_workload = if language == "xsh" { "short-lived" } else { "long-lived" }
  let workload = one_of("workload", outcome.option(context, "workload"), ["long-lived", "short-lived", "worker"], fallback_workload)?
  if language == "xsh" and workload != "short-lived" {
    return Err(remote.usage(f"--workload {workload} does not fit the XSH producer: it sends finished operations, without the interval frames that show a running service is alive. Use --workload short-lived, or the TypeScript or Rust producer"))
  }
  if workload == "worker" and language != "typescript" {
    return Err(remote.usage("--workload worker is for the TypeScript producer; the Rust producer has no Worker form"))
  }
  let payload = if language == "xsh" { xsh_steps(service) } else { package_steps(service, language, workload) }
  let mutates_word = " (changes state)"
  let version = if language == "xsh" { XSH_PRODUCER_VERSION } else { PRODUCER_VERSION }
  let frames_text = if language == "xsh" or workload == "worker" { "off" } else { "on" }
  var lines: List[Str] = [f"init {service}: {language}, {workload}, producer {version}, frames {frames_text}"]
  let steps = payload.get("steps")?.require(List[Map[Any]])?
  for index in range(steps.len()) {
    let item = steps[index]
    let mutates = item.get("mutates")?.require(Bool)?
    let title = item.get("title")?.require(Str)?
    let changed = if mutates { mutates_word } else { "" }
    lines += ["", f"{index + 1}. {title}{changed}"]
    for command in item.get("commands")?.require(List[Str])? { lines += ["   " + command] }
    let snippet = item.get("snippet")?.require(Str?)?
    if snippet != null {
      let text = snippet ?? ""
      for line in text.split("\n") { lines += ["   " + line] }
    }
    lines += ["   " + (item.get("note")?.require(Str)? ?? "")]
  }
  Ok(outcome.result(payload, lines, {}))
}
