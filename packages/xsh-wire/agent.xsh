##! The Stats Linux agent: samples this host and uploads STB2 batches to a Stats installation.
use ack
use batch
use collector
use config
use delivery

const VERSION = "xsh-0.1.0"
const CREDENTIAL_RETRY_S = 60
const SYSTEM_MS = 3600000
const FINAL_FLUSH_MS = 5000
const FINAL_TIMEOUT_MS = 2000

type Report = {sampled: Int, sample_failures: Int, accepted: Int, duplicates: Int, rejected: Int, undeliverable: Int, upload_failures: Int}
type State = {
  queue: delivery.Queue, waits: delivery.Backoff, log: delivery.FailureLog, power: collector.PowerState, token: Str,
  token_rejected: Bool, system_due_ms: Int, report: Report,
}
type Host = {settings: config.Config, boot: Str, system: batch.SystemInfo?}
# A null retry means the upload settled: the samples were delivered or can never be.
type Attempt = {state: State, retry_ms: Int?}
enum Outcome { Sent(ack.Ack), Failed(delivery.Failure) }

proc now_ms() [time, error] -> Result[Int, Error] { Ok(time.boottime()? / 1000000) }

proc post(settings: config.Config, token: Str, body: Bytes, sent: List[Str], timeout_ms: Int) [net] -> Outcome {
  let answer = net.request({
    method: "POST", url: f"{settings.endpoint}/ingest/v2/batches", body: body, timeout: time.millis(timeout_ms),
    headers: [
      {name: "Authorization", value: f"Bearer {token}"}, {name: "Content-Type", value: "application/vnd.stats.ingest.v2"},
      {name: "User-Agent", value: f"stats/{VERSION}"},
    ],
    # One byte over the acknowledgment's bound, so that an oversized one is refused rather than cut to fit.
    redirects: 0, redirect_limit: "return", max_body_bytes: 513, truncate_body: true,
  })
  match answer {
    Err(NetError.Timeout) => .Failed(.Retryable("request timed out"))
    Err(error) => .Failed(.Retryable(f"network: {error.message}"))
    Ok(response) => {
      let headers = {[header.name.lower()]: header.value for header in response.headers}
      if response.status != 200 or (headers.get("content-type") ?? "") != "application/vnd.stats.ingest-ack.v2" {
        return .Failed(delivery.status_failure(response.status, headers.get("retry-after") ?? null, response.body))
      }
      match ack.decode(response.body, sent) {
        Ok(receipt) => .Sent(receipt)
        Err(error) => .Failed(.Protocol(error.message))
      }
    }
  }
}

proc collect(state: State, scope: collector.Scope) [fs, env, process, time, error] -> State {
  match collector.sample(scope, state.power) {
    Ok(reading) => {...state,
      queue: delivery.push(state.queue, reading.sample), power: reading.power, report: {...state.report, sampled: state.report.sampled + 1},
    }
    Err(_) => {...state, report: {...state.report, sample_failures: state.report.sample_failures + 1}}
  }
}

proc failed(state: State, failure: delivery.Failure, lost: Int) [time, io, error] -> Result[Attempt, Error] {
  let logged = delivery.note(state.log, failure, now_ms()?)
  if logged.line != null { eprint $logged.line }
  let noted = {...state, log: logged.log}
  if lost > 0 {
    let report = {...state.report, undeliverable: state.report.undeliverable + lost}
    return Ok(Attempt(state: {...noted, queue: delivery.remove(state.queue, lost), report: report}, retry_ms: null))
  }
  let asked: Int? = match failure {
    delivery.Credential(_) => CREDENTIAL_RETRY_S
    delivery.RateLimited(seconds) => seconds
    else => null
  }
  let pause = delivery.delay(state.waits, asked)
  let report = {...state.report, upload_failures: state.report.upload_failures + 1}
  Ok(Attempt(state: {...noted, waits: pause.after, token_rejected: failure is delivery.Credential(_), report: report}, retry_ms: pause.ms))
}

proc flush(state: State, host: Host, timeout_ms: Int) [net, time, io, error] -> Result[Attempt, Error] {
  let samples = state.queue.samples |> take(delivery.batch_size(state.queue))
  if samples.is_empty() { return Ok(Attempt(state:, retry_ms: null)) }
  let now = now_ms()?
  let system = if now >= state.system_due_ms { host.system } else { null }
  let encoded = batch.encode(batch.Batch(hostId: host.settings.host, bootId: host.boot, system:, samples:))
  guard let frame = encoded else { return failed(state, .Permanent("the oldest sample cannot be encoded"), 1) }
  let sent = [f"{sample.seq}" for sample in samples |> take(frame.samples)]
  match post(host.settings, state.token, frame.body, sent, timeout_ms) {
    Sent(receipt) => {
      let report = {...state.report,
        accepted: state.report.accepted + receipt.accepted, duplicates: state.report.duplicates + receipt.duplicates,
        rejected: state.report.rejected + receipt.rejected.len(),
      }
      Ok(Attempt(retry_ms: null, state: {...state,
        queue: delivery.remove(state.queue, frame.samples), waits: delivery.fresh(state.waits.seed), log: delivery.QUIET, report: report,
        system_due_ms: if system == null { state.system_due_ms } else { now + SYSTEM_MS },
      }))
    }
    Failed(failure) => failed(state, failure, if failure is delivery.Permanent(_) or failure is delivery.Protocol(_) { frame.samples } else { 0 })
  }
}

proc reload_token(state: State, path: Path) [fs, process, io, error] -> State {
  match config.token(path) {
    Ok(token) => {...state, token: token, token_rejected: false}
    Err(error) => {
      eprint f"stats: token reload failed: {error.message}"
      {...state, token_rejected: false}
    }
  }
}

# One loop serves both timers. Each next deadline is counted from the end of the work before it, as the Rust agent's sleeps are.
proc serve(host: Host, token: Str) [fs, env, net, process, time, io, error] -> Result[Report, Error] {
  let settings = host.settings
  var state = State(
    queue: delivery.Queue(samples: [], limit: settings.queue, dropped: 0), waits: delivery.fresh(process.current_pid()?), log: delivery.QUIET,
    power: collector.NO_POWER, token:, token_rejected: false, system_due_ms: 0,
    report: Report(sampled: 0, sample_failures: 0, accepted: 0, duplicates: 0, rejected: 0, undeliverable: 0, upload_failures: 0),
  )
  var sample_at = 0
  var upload_at = now_ms()? + settings.upload_ms
  while unix.take_signals()?.is_empty() {
    if now_ms()? >= sample_at {
      state = collect(state, settings.scope)
      sample_at = now_ms()? + settings.sample_ms
    }
    if now_ms()? >= upload_at {
      if state.token_rejected { state = reload_token(state, settings.token_file) }
      let attempt = flush(state, host, settings.timeout_ms)?
      state = attempt.state
      let pause = attempt.retry_ms ?? (if state.queue.samples.len() > 2 { 0 } else { settings.upload_ms })
      upload_at = now_ms()? + pause
    }
    let next = if sample_at < upload_at { sample_at } else { upload_at }
    let idle = next - now_ms()?
    if idle > 0 { let _ = unix.poll_fds([], timeout: time.millis(idle))? }
  }
  let deadline = now_ms()? + FINAL_FLUSH_MS
  while !state.queue.samples.is_empty() and now_ms()? < deadline {
    let attempt = flush(state, host, if settings.timeout_ms < FINAL_TIMEOUT_MS { settings.timeout_ms } else { FINAL_TIMEOUT_MS })?
    state = attempt.state
    if attempt.retry_ms != null { break }
  }
  let lost = state.report.undeliverable + state.queue.samples.len() + state.queue.dropped
  Ok({...state.report, undeliverable: lost})
}

## Prints one sample as JSON, without network access or a configuration.
cli main once() [fs, env, process, time, io, error] {
  let scope = collector.Scope(families: config.FAMILIES, virtual_interfaces: false, virtual_filesystems: false, services: [])
  print (json.encode(collector.sample(scope)?.sample)?)
}

## Runs the agent in the foreground until SIGTERM or SIGINT, then sends what is queued.
cli main start(file: Path) [fs, env, net, process, time, io, error] {
  let settings = config.load(file)?
  let token = config.token(settings.token_file)?
  let boot = p"/proc/sys/kernel/random/boot_id".read_text()?.trim()
  let system = collector.host(VERSION)
  if system == null { eprint "stats: system information is unavailable; the host page will not show it" }
  unix.signal_setup(["TERM", "INT"])?
  let report = serve(Host(settings:, boot:, system:), token)?
  eprint f"telemetry stopped: sampled={report.sampled} sample_failures={report.sample_failures} accepted={report.accepted} duplicates={report.duplicates} rejected_by_server={report.rejected} dropped_local={report.undeliverable} upload_failures={report.upload_failures}"
}
