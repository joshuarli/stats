##! Upload policy: the bounded queue, retry delays, and what each failure means. No effects.
use batch

const BASE_MS = 1000
const MAX_MS = 60000
const REPEAT_MS = 60000

## Why an upload failed. Retryable, RateLimited and Credential failures keep the samples; the others drop them.
export enum Failure { Retryable(Str), RateLimited(Int?), Credential(Str), Permanent(Str), Protocol(Str) }
## Samples waiting to be sent, oldest first, and how many were lost to the bound.
export type Queue = {samples: List[batch.Sample], limit: Int, dropped: Int}
## The next retry delay and the state of its jitter.
export type Backoff = {next_ms: Int, seed: Int}
## A delay to wait and the state that follows it.
export type Delay = {ms: Int, after: Backoff}
## The last failure printed, when, and how many repeats were withheld since.
export type FailureLog = {line: Str?, at_ms: Int, withheld: Int}
## A line to print, if any, and the log that follows it.
export type Logged = {line: Str?, log: FailureLog}

## A log that has printed nothing.
export const QUIET = FailureLog(line: null, at_ms: 0, withheld: 0)

## Adds a sample, dropping the oldest when the queue is full.
export pure push(queue: Queue, sample: batch.Sample) -> Queue {
  let full = queue.samples.len() >= queue.limit
  let kept = if full { queue.samples |> drop(1) } else { queue.samples }
  {...queue, samples: kept + [sample], dropped: queue.dropped + (if full { 1 } else { 0 })}
}

## A caught-up queue sends two samples at a time and a backlog up to sixteen.
export pure batch_size(queue: Queue) -> Int { if queue.samples.len() > 2 { 16 } else { 2 } }

## Removes the oldest `count` samples after the server took them or they proved undeliverable.
export pure remove(queue: Queue, count: Int) -> Queue { {...queue, samples: queue.samples |> drop(count)} }

## The state before any failure.
export pure fresh(seed: Int) -> Backoff { Backoff(next_ms: BASE_MS, seed: seed % 2147483646 + 1) }

pure capped(ms: Int) -> Int { if ms > MAX_MS { MAX_MS } else { ms } }

## The wait before the next attempt. A server's request replaces the delay but still counts as a failure.
export pure delay(after: Backoff, retry_after_s: Int?) -> Delay {
  let seed = after.seed * 48271 % 2147483647
  let next = Backoff(next_ms: capped(after.next_ms * 2), seed:)
  if retry_after_s != null {
    # The bound comes first, so a huge request cannot overflow the conversion to milliseconds.
    let asked = if retry_after_s > MAX_MS / 1000 { MAX_MS } else { retry_after_s * 1000 }
    return Delay(ms: if asked < BASE_MS { BASE_MS } else { asked }, after: next)
  }
  Delay(ms: capped(after.next_ms + seed % (BASE_MS / 5)), after: next)
}

## The meaning of a response status other than 200.
export pure status_failure(status: Int, retry_after: Str?, body: Bytes) -> Failure {
  if status in [400, 404, 413, 422] {
    let words = rx"[^\x20-\x7e]".replace(body.utf8() ?? "", with: "")[..200]
    return .Permanent(if words == "" { f"server returned {status}" } else { f"server returned {status}: {words}" })
  }
  if status in [410, 415] { return .Protocol(f"server returned {status}: it does not accept ingest protocol v2") }
  if status in [401, 403] { return .Credential(f"server returned {status}") }
  if status == 429 {
    let seconds = retry_after ?? ""
    return .RateLimited(if rx"\A[0-9]{1,15}\z".matches(seconds) { seconds.parse_int() ?? null } else { null })
  }
  if status >= 200 and status <= 299 { return .Protocol(f"server returned {status} without an acknowledgment") }
  .Retryable(f"server returned {status}")
}

## One line for a person.
export pure describe(failure: Failure) -> Str {
  match failure {
    Retryable(reason) => f"retryable: {reason}"
    RateLimited(seconds) => if seconds == null { "rate limited" } else { f"rate limited for {seconds}s" }
    Credential(reason) => f"credential rejected: {reason}"
    Permanent(reason) => f"permanent: {reason}"
    Protocol(reason) => f"protocol: {reason}"
  }
}

## Prints a new failure at once and a repeated one at most every minute, with its count.
export pure note(log: FailureLog, failure: Failure, now_ms: Int) -> Logged {
  let line = f"stats: upload failed: {describe(failure)}"
  if log.line != line { return Logged(line:, log: FailureLog(line:, at_ms: now_ms, withheld: 0)) }
  if now_ms - log.at_ms < REPEAT_MS { return Logged(line: null, log: {...log, withheld: log.withheld + 1}) }
  Logged(line: f"{line} (repeated {log.withheld + 1} times)", log: FailureLog(line:, at_ms: now_ms, withheld: 0))
}
