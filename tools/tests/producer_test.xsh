##! The XSH producer and statsctl against a real receiver on the local stack.
use observe_codec
use observe_model
use stats_producer

const DAY_MS = 86400000
const HOST = "h_0123456789abcdef0123456789abcdef"
const TOKEN = "tok-4f9c2e7a-SECRET"

type Stack = {child: ProcessHandle, directory: Path, statsUrl: Str, ingestOrigin: Str, hostId: Str, healthUrl: Str}
type Ready = {statsUrl: Str, ingestOrigin: Str, hostId: Str, healthUrl: Str}
type Credentials = {ingestToken: Str}
type Ran = {code: Int, output: Str, payload: Any}

proc ready(directory: Path) -> Result[Ready, Error] {
  for _ in range(500) {
    let text = (directory / "ready.json").read_text() ?? ""
    if text.ends_with("\n") { return json.decode(text)?.require(Ready) }
    time.sleep(20ms)?
  }
  fail (directory / "stack.err").read_text()?
}

proc start(ctx) -> Result[Stack, Error] {
  let directory = test.temp_dir(ctx, name: "local-stack")?
  let command = process.command_argv("xsh", ["xsh", "tools/local_stack.xsh", "--", (directory / "state").display()], stdout: directory / "ready.json", stderr: directory / "stack.err")
  let child = spawn command?
  let found = ready(directory)?
  Ok(Stack(child:, directory:, statsUrl: found.statsUrl, ingestOrigin: found.ingestOrigin, hostId: found.hostId, healthUrl: found.healthUrl))
}

proc statsctl(stack: Stack, arguments: List[Str]) -> Result[Ran, Error] {
  let argv = ["xsh", "packages/xsh-statsctl/statsctl.xsh", "--"] + arguments + ["--json"]
  let ran = process.capture(process.command_argv("xsh", argv, env: {STATS_URL: stack.statsUrl}))?
  let output = ran.stdout.decode_lossy() + ran.stderr.decode_lossy()
  let payload: Any = json.get(json.decode(ran.stdout.decode_lossy())?, ["payload"]) ?? null
  Ok(Ran(code: ran.status.exit_code()?, output:, payload:))
}

proc configured(ctx, name: Str, endpoint: Str, service: Str, host: Str, token: Str) -> Result[stats_producer.Config, Error] {
  let path = test.temp_dir(ctx, name: "config")? / f"{name}.json"
  path.write(json.encode({endpoint: endpoint, service: service, host: host, token: token})?)?
  path.chmod(0o600)?
  let loaded = stats_producer.load(path)?
  guard let config = loaded else { fail "the configuration was not read" }
  Ok(config)
}

proc finished(id: Str, name: Str = "job.run", outcome: Str = "ok", duration: Int = 5, error_code: Str? = null, ended_ms: Int = 0) -> stats_producer.Operation {
  let ended = if ended_ms == 0 { time.now() - 1000 } else { ended_ms }
  stats_producer.Operation(id:, ended_ms: ended, name:, outcome:, duration_ms: duration, work: {bytes: 1}, release: "r1", error_code:)
}

proc sent(config: stats_producer.Config, events: List[stats_producer.Event]) -> Result[Str, Error] {
  let batch = stats_producer.batches(events)?[0]
  Ok(match stats_producer.send(config, batch) {
    stats_producer.Acknowledged(stored) => f"stored {stored.accepted} known {stored.duplicate}"
    stats_producer.Conflict(refusal) => f"conflict {refusal.code} {refusal.id ?? "-"}"
    stats_producer.Refused(refusal) => f"refused {refusal.code} {refusal.id ?? "-"}"
    stats_producer.RateLimited => "rate limited"
    stats_producer.Misconfigured(code) => f"misconfigured {code}"
    stats_producer.Uncertain(code) => f"uncertain {code}"
  })
}

pure wire(made: stats_producer.Operation) -> Result[Str, Error] {
  var event: Map[Any] = {
    schemaVersion: 1, eventId: made.id, atMs: made.ended_ms, operation: made.name, outcome: made.outcome,
    durationMs: made.duration_ms, work: made.work, release: made.release, service: "tansu", host: HOST,
  }
  if made.error_code != null { event["error"] = {code: made.error_code} }
  json.encode({events: [event]})
}

pure counts(size: Int) -> Map[Int] {
  var made: Map[Int] = {}
  for index in range(size) { made[f"k{index}"] = index }
  made
}

test the_producer_refuses_exactly_what_the_receiver_refuses { |ctx|
  let now = 1793966400000
  let config = configured(ctx, "offline", "https://stats.test", "tansu", HOST, TOKEN)?
  let base = {...finished("base"), ended_ms: now - 1000}
  let a32 = "a".repeat(32)?
  let a33 = "a".repeat(33)?
  let a64 = "a".repeat(64)?
  let a65 = "a".repeat(65)?
  var cases: List[stats_producer.Operation] = [base]
  for id in ["E.1:2_3-4", a64, a65, "", "-a", "a b", "a\n", "é"] { cases += [{...base, id: id}] }
  for ended in [now, now + 300000, now + 300001, now - 7 * DAY_MS, now - 7 * DAY_MS + 1, 0, -1] { cases += [{...base, ended_ms: ended}] }
  for name in ["note.Save_2-x", a64, a65, "", "Job", "1job", "job run", "job\n", "jöb"] { cases += [{...base, name: name}] }
  for outcome in ["failed", "timed_out", "output_limit", "ok-2", a32, a33, "", "OK", "a.b"] { cases += [{...base, outcome: outcome}] }
  for duration in [0, DAY_MS, DAY_MS + 1, -1] { cases += [{...base, duration_ms: duration}] }
  let works: List[Map[Int]] = [
    {}, {bytes: 0, a_1: 1000000000000}, {bytes: 1000000000001}, {bytes: -1}, {Bytes: 1}, {"a-b": 1},
    map.empty().set(a32, 1), map.empty().set(a33, 1), counts(16), counts(17),
  ]
  for work in works { cases += [{...base, work: work}] }
  for release in ["1.0+b:2", a64, a65, "", "+1", "r 1", "r\n"] { cases += [{...base, release: release}] }
  for code in ["exit.nonzero", "a-b_c.9", a64, a65, "", "Exit", "9a", "a b", "é"] { cases += [{...base, error_code: code}] }
  for made in cases {
    cases += [{...made, outcome: if made.outcome == "ok" { "failed" } else { made.outcome }, error_code: made.error_code ?? "exit.nonzero"}]
  }
  var accepted = 0
  for made in cases {
    let received = match observe_codec.decode_batch(wire(made)?, "tansu", now) {
      Ok(_) => ""
      Err(observe_model.DecodeError.Refused {code, ..}) => code
      Err(failure) => failure.message
    }
    let built = match stats_producer.build(config, made, now) {
      Ok(event) => {
        accepted += 1
        assert json.decode(event.json)? == json.get(json.decode(wire(made)?)?, ["events", 0])?, event.json
        ""
      }
      Err(stats_producer.EventError.Refused {code, ..}) => code
      Err(failure) => failure.message
    }
    assert built == received, f"{wire(made)?}: {built} and {received}"
  }
  assert accepted > 30 and cases.len() - accepted > 60
}

test a_receiver_stores_recognizes_and_refuses_events { |ctx|
  let stack = start(ctx)?
  defer { let _ = stack.child.cancel(signal: "TERM", kill_after: 15s) }
  let credentials = stack.directory / "boxes.json"
  let created = statsctl(stack, ["service", "create", "--name", "boxes", "--host", stack.hostId, "--health-url", f"{stack.healthUrl}?service=boxes", "--credential-file", credentials.display()])?
  assert created.code == 0, created.output
  let token = json.read(credentials)?.require(Credentials)?.ingestToken
  let config = configured(ctx, "boxes", stack.ingestOrigin, "boxes", stack.hostId, token)?
  let now = time.now()
  let first = stats_producer.build(config, finished("job-1"), now)?
  let second = stats_producer.build(config, finished("job-2", outcome: "failed", error_code: "exit.nonzero"), now)?
  let third = stats_producer.build(config, finished("job-3"), now)?
  let changed = stats_producer.build(config, finished("job-1", duration: 6), now)?
  let eight_days_ago = now - 8 * DAY_MS
  let old = stats_producer.build(config, finished("job-0", ended_ms: eight_days_ago), eight_days_ago)?
  assert sent(config, [first, second])? == "stored 2 known 0"
  assert sent(config, [first, second])? == "stored 0 known 2"
  assert sent(config, [changed])? == "conflict event_conflict job-1"
  assert sent(config, [changed, third])? == "conflict event_conflict -"
  assert sent(config, [old, third])? == "refused expired_event -"
  assert sent(config, [old])? == "refused expired_event job-0"
  assert sent(config, [third])? == "stored 1 known 0", "a refused batch stores nothing"
  assert sent(config, [stats_producer.Event(id: "bad", json: third.json.replace("job.run", with: "Job Run"))])? == "refused invalid_operation bad"
  assert sent(configured(ctx, "token", stack.ingestOrigin, "boxes", stack.hostId, TOKEN)?, [third])? == "misconfigured unauthorized"
  assert sent(configured(ctx, "service", stack.ingestOrigin, "other", stack.hostId, token)?, [third])? == "misconfigured unauthorized"
}

type Application = {source: Str, operations: List[Any]}
type Verdict = {verdict: Str}

test a_new_service_is_registered_instrumented_and_read_back { |ctx|
  let stack = start(ctx)?
  defer { let _ = stack.child.cancel(signal: "TERM", kill_after: 15s) }
  let credentials = stack.directory / "shop.json"
  let created = statsctl(stack, ["service", "create", "--name", "shop", "--host", stack.hostId, "--health-url", f"{stack.healthUrl}?service=shop", "--credential-file", credentials.display()])?
  assert created.code == 0, created.output
  assert credentials.metadata()?.mode.bit_and(0o777) == 0o600
  let token = json.read(credentials)?.require(Credentials)?.ingestToken
  assert token not in created.output

  let config = configured(ctx, "shop", stack.ingestOrigin, "shop", stack.hostId, token)?
  let ended = time.now() - 180000
  let events = [
    stats_producer.build(config, finished(f"cart-{index}", name: "cart.view", ended_ms: ended), ended)? for index in range(5)
  ] + [stats_producer.build(config, finished("checkout", name: "checkout", outcome: "failed", error_code: "exit.nonzero", ended_ms: ended), ended)?]
  assert sent(config, events)? == "stored 6 known 0"
  let observed = statsctl(stack, ["observe", "application", "--service", "shop", "--window", "1h"])?
  assert observed.code == 0, observed.output
  let application = observed.payload.require(Application)?
  assert application.source == "application"
  let totals = [f"{json.get(row, ["operation"])?.require(Str)?} {json.get(row, ["events"])?.require(Int)?} {json.get(row, ["failed"])?.require(Int)?}" for row in application.operations] |> sort()
  assert totals == ["cart.view 5 0", "checkout 1 1"]

  let policy = stack.directory / "policy.json"
  policy.write(json.encode({schema: "statsctl-policy/1", id: "shop-cpu", hypothesis: "The release uses at least 10% less host CPU.", service: "shop", metric: "host.cpu", direction: "decrease", minChangePercent: 10, floor: 2, window: "1h"})?)?
  for version in ["local1", "local2"] {
    let marked = statsctl(stack, ["deploy", "mark", "--service", "shop", "--version", version, "--token-file", credentials.display()])?
    assert marked.code == 0, marked.output
  }
  let inspected = statsctl(stack, ["service", "inspect", "--service", "shop"])?
  assert json.get(inspected.payload, ["latest", "version"])?.require(Str)? == "local2"
  let usage = statsctl(stack, ["services", "usage", "--window", "1h"])?
  assert usage.code == 0 and "not_listed" in usage.output, usage.output
  let verified = statsctl(stack, ["verify", "--service", "shop", "--deployment", "latest", "--policy", policy.display()])?
  assert verified.code == 5, verified.output
  assert verified.payload.require(Verdict)?.verdict == "pending"
  let ghost = statsctl(stack, ["observe", "application", "--service", "ghost", "--window", "1h"])?
  assert ghost.code == 4 and "not_found" in ghost.output, ghost.output
}

proc trickle(listener: TcpListener) -> Result[Str, Error] {
  let connection = listener.accept(timeout: 10s)?
  defer { let _ = connection.close() }
  connection.send(b"HTTP/1.1 200 OK\r\nContent-Length: 4000\r\n\r\n")?
  for _ in range(40) {
    if connection.send(b" ", timeout: 1s) is Err(_) { break }
    time.sleep(50ms)?
  }
  Ok("")
}

test an_unfinished_answer_is_uncertain_within_the_deadline { |ctx|
  let silent = net.listen("127.0.0.1", 0)?
  let trickling = net.listen("127.0.0.1", 0)?
  let closed = net.listen("127.0.0.1", 0)?
  let closed_port = closed.port
  closed.close()?
  for item in [{port: silent.port, code: "timeout"}, {port: trickling.port, code: "timeout"}, {port: closed_port, code: "connect"}] {
    let config = configured(ctx, f"p{item.port}", f"http://127.0.0.1:{item.port}", "tansu", HOST, TOKEN)?
    let batch = stats_producer.batches([stats_producer.build(config, finished("job-1"), time.now())?])?[0]
    let started = time.monotonic()?
    let roles = if item.port == trickling.port { ["send", "trickle"] } else { ["send"] }
    let answers = roles |> par-map(jobs: 2) { |role|
      if role == "trickle" { trickle(trickling) ?? "" } else {
        match stats_producer.send(config, batch, deadline: 500ms) { stats_producer.Uncertain(code) => code, else => "answered" }
      }
    } |> collect()
    assert answers[0] == item.code, answers[0]
    assert time.monotonic()? - started < 5000000000
  }
}

test the_readme_copy_notices_an_edit { |ctx|
  let consumer = test.temp_dir(ctx, name: "consumer")?
  (consumer / "lib").mkdir()?
  (consumer / "tests").mkdir()?
  let readme = p"packages/xsh-producer/README.md".read_text()?
  (consumer / "tests/pin_test.xsh").write(readme.split("```xsh\n")[1].split("```")[0])?
  let copy = readme.split("```sh\n")[1].split("```")[0]
  let root = p".".resolve()?
  let copied = process.capture(process.command_argv("sh", ["sh", "-euc", copy], cwd: consumer, env: {STATS: root.display()}))?
  assert copied.status.ok, copied.stderr.decode_lossy()
  assert process.capture(process.command_argv("xsht", ["xsht", "test"], cwd: consumer))?.status.ok
  let module = consumer / "lib/stats_producer.xsh"
  module.write(module.read_text()? + "\n")?
  let edited = process.capture(process.command_argv("xsht", ["xsht", "test"], cwd: consumer))?
  assert !edited.status.ok
  assert "copy lib/stats_producer.xsh from Stats again" in edited.stdout.decode_lossy() + edited.stderr.decode_lossy()
}
