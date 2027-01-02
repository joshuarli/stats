##! State shared by the worker threads, and the runtime snapshot built from it.
use observations
use runtime

## Request worker count; the last slot runs scheduled jobs.
export const REQUEST_WORKERS = 16
## Worker slot that runs scheduled jobs.
export const SCHEDULER_SLOT = 16
## Total slots in the shared runtime state file.
export const WORKER_SLOTS = 17
## Shared state file size in bytes.
export const STATE_BYTES = 292
const OFF_SHUTDOWN = 0
const OFF_CHECKPOINT_VALID = 4
const OFF_CKPT_BUSY = 8
const OFF_CKPT_LOG = 12
const OFF_CKPT_CHECKPOINTED = 16
# Each slot holds four counters: done, active, and the low and high halves of response bytes.
const OFF_SLOTS = 20
const SLOT_BYTES = 16

type Counters = {active: Int, response_bytes: Int, checkpoint: runtime.CheckpointInfo?}
## What one runtime snapshot describes.
export type Subject = {state_path: Path, database: Path, metrics_database: Path, observe_dir: Path, identity: Any, start_time_ms: Int}

pure state_u32(data: Bytes, offset: Int) -> Int {
  match bytes.unpack_le(data, 4, offset: offset as UInt) {
    Ok(value) => value
    Err(_) => 0
  }
}

pure done_offset(slot: Int) -> Int { OFF_SLOTS + slot * SLOT_BYTES }
pure active_offset(slot: Int) -> Int { done_offset(slot) + 4 }
pure bytes_lo_offset(slot: Int) -> Int { done_offset(slot) + 8 }
pure bytes_hi_offset(slot: Int) -> Int { done_offset(slot) + 12 }

## Create or reset the shared runtime state file.
export proc create_state(path: Path) -> Result[Unit, Error] {
  path.write(bytes.zero(STATE_BYTES)?, mode: 0o600)
}

## Ask every worker to stop accepting new requests and exit.
export proc request_shutdown(map: SharedMap) -> Result[Unit, Error] {
  map.store_u32(offset: OFF_SHUTDOWN as UInt, value: 1 as UInt, order: .Release)
}

## Whether shutdown has been requested in a shared state snapshot.
export pure shutdown_requested(data: Bytes) -> Bool {
  state_u32(data, OFF_SHUTDOWN) != 0
}

## Whether shutdown has been requested, read through a worker mapping.
export proc shutdown_flag(map: SharedMap) -> Result[Bool, Error] {
  let flag: Int = map.load_u32(offset: OFF_SHUTDOWN as UInt, order: .Acquire)?
  Ok(flag != 0)
}

## Mark one worker slot finished.
export proc mark_done(map: SharedMap, slot: Int) -> Result[Unit, Error] {
  map.store_u32(offset: done_offset(slot) as UInt, value: 1 as UInt, order: .Release)
}

## Whether every worker slot has finished, read from the state file.
export proc workers_done(path: Path) -> Result[Bool, Error] {
  let data = path.read_bytes()?
  for slot in range(WORKER_SLOTS) {
    guard state_u32(data, done_offset(slot)) != 0 else { return Ok(false) }
  }
  Ok(true)
}

## Whether every request worker slot has finished.
export proc request_workers_done(path: Path) -> Result[Bool, Error] {
  let data = path.read_bytes()?
  for slot in range(REQUEST_WORKERS) {
    guard state_u32(data, done_offset(slot)) != 0 else { return Ok(false) }
  }
  Ok(true)
}

## Whether every request worker is either draining a request or already done.
export proc accept_drained(path: Path) -> Result[Bool, Error] {
  let data = path.read_bytes()?
  for slot in range(REQUEST_WORKERS) {
    if state_u32(data, done_offset(slot)) == 0 and state_u32(data, active_offset(slot)) == 0 { return Ok(false) }
  }
  Ok(true)
}

## Record that a worker slot entered or left a request.
export proc worker_active(map: SharedMap, slot: Int, active: Bool) -> Result[Unit, Error] {
  let value: UInt = if active { 1 } else { 0 }
  map.store_u32(offset: active_offset(slot) as UInt, value: value, order: .Release)
}

## Add delivered response bytes for one worker slot.
export proc worker_finish(map: SharedMap, slot: Int, response_bytes: Int) -> Result[Unit, Error] {
  let lo: Int = map.load_u32(offset: bytes_lo_offset(slot) as UInt, order: .Acquire)?
  let hi: Int = map.load_u32(offset: bytes_hi_offset(slot) as UInt, order: .Acquire)?
  let total = hi * 4294967296 + lo + response_bytes
  let new_lo: UInt = total % 4294967296
  let new_hi: UInt = total / 4294967296
  map.store_u32(offset: bytes_lo_offset(slot) as UInt, value: new_lo, order: .Release)?
  map.store_u32(offset: bytes_hi_offset(slot) as UInt, value: new_hi, order: .Release)
}

## Publish the latest truncating checkpoint result for runtime snapshots.
export proc set_checkpoint(map: SharedMap, busy: Int, log: Int, checkpointed: Int) -> Result[Unit, Error] {
  map.store_u32(offset: OFF_CKPT_BUSY as UInt, value: busy as UInt, order: .Relaxed)?
  map.store_u32(offset: OFF_CKPT_LOG as UInt, value: log as UInt, order: .Relaxed)?
  map.store_u32(offset: OFF_CKPT_CHECKPOINTED as UInt, value: checkpointed as UInt, order: .Relaxed)?
  map.store_u32(offset: OFF_CHECKPOINT_VALID as UInt, value: 1 as UInt, order: .Release)
}

proc counters(path: Path) -> Result[Counters, Error] {
  let data = path.read_bytes()?
  var active = 0
  var response_bytes = 0
  for slot in range(WORKER_SLOTS) {
    active += state_u32(data, active_offset(slot))
    response_bytes += state_u32(data, bytes_hi_offset(slot)) * 4294967296 + state_u32(data, bytes_lo_offset(slot))
  }
  let checkpoint: runtime.CheckpointInfo? = if state_u32(data, OFF_CHECKPOINT_VALID) == 0 { null } else {
    runtime.CheckpointInfo(busy: state_u32(data, OFF_CKPT_BUSY), log: state_u32(data, OFF_CKPT_LOG), checkpointed: state_u32(data, OFF_CKPT_CHECKPOINTED))
  }
  Ok(Counters(active:, response_bytes:, checkpoint:))
}

## Measure the process, its workers and its databases.
export proc snapshot(subject: Subject) -> Result[runtime.RuntimeSnapshot, Error] {
  let count = counters(subject.state_path)?
  let databases = [
    runtime.sqlite_entry("installation", subject.database, 0, 0, 0, 0, 0, count.checkpoint, null),
    runtime.sqlite_entry("metrics:infra", subject.metrics_database, 0, 0, 0, 0, 0, null, null),
    @observations.entries(subject.observe_dir)?,
  ]
  Ok(runtime.make_snapshot(time.now(), subject.identity, runtime.measure_process(subject.start_time_ms), count.active, 0, count.response_bytes, databases, null, 0))
}
