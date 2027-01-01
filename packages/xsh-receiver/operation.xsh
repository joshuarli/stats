##! Typed workload counts for a single host ingest operation.
use meter
use storage

## Counts of sample rejections by production reason.
export type Rejections = {invalid_sample: Int, too_old: Int, conflict: Int}
## The host.ingest workload, excluding SQL and duration measurements.
export type Work = {received: Int, persisted: Int, duplicate: Int, rejected: Rejections, inputBytes: Int}
## Operation kind represented by the receiver.
export enum Kind: Str { HostIngest = "host.ingest" }
## Measured work and SQLite activity for one completed host ingest attempt.
export type Summary = {operation: Kind, work: Work, rows: meter.Rows, durationMs: Int}
enum RejectionCode { InvalidSample, TooOld, Conflict }

pure rejection_code(code: Str) -> Result[RejectionCode, Error] {
  match code {
    "invalid_sample" => .InvalidSample,
    "too_old" => .TooOld,
    "conflict" => .Conflict,
    else => fail "unknown ingest rejection",
  }
}

## Initialize the work for a request before sample admission.
export pure empty(input_bytes: Int) -> Work {
  Work(received: 0, persisted: 0, duplicate: 0, rejected: Rejections(invalid_sample: 0, too_old: 0, conflict: 0), inputBytes: input_bytes)
}

## Describe a committed ingest using its complete classified outcome.
export pure completed(input_bytes: Int, received: Int, outcome: storage.Outcome) -> Result[Work, Error] {
  fail "invalid ingest counts" if input_bytes < 0 or received < 0 or outcome.accepted < 0 or outcome.duplicates < 0
  fail "incomplete ingest outcome" unless outcome.accepted + outcome.duplicates + outcome.rejected.len() == received
  var invalid_sample = 0
  var too_old = 0
  var conflict = 0
  for item in outcome.rejected {
    match rejection_code(item.code)? {
      InvalidSample => { invalid_sample += 1 },
      TooOld => { too_old += 1 },
      Conflict => { conflict += 1 },
    }
  }
  Work(received:, persisted: outcome.accepted, duplicate: outcome.duplicates, rejected: Rejections(invalid_sample:, too_old:, conflict:), inputBytes: input_bytes)
}
