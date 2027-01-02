##! Bounded, offline observer alert journals.
##! Unknown JSON fields are ignored, but pending output is projected to the
##! delivery fields only. Dates outside canonical UTC milliseconds fail closed.

enum Transition: Str { Open = "open", Resolve = "resolve" }
enum Delivery: Str { Pending = "pending", Unconfigured = "unconfigured" }
enum Runner: Str { Primary = "smolrunners", Worker = "smolrunners-worker" }
## The simulated result of attempting delivery.
export enum DeliveryOutcome { Success, Failure }
type Alert = {condition: Str, transition: Transition, delivery: Delivery}
type DeliveryRecord = {id: Str, at: Str}
type PendingAlert = {id: Str, at: Str, condition: Runner, transition: Transition}
type Snapshot = {open: List[Str], pending: List[PendingAlert]}
type Reconstruction = {snapshot: Snapshot, used_ids: Set[Str], alert_count: Int, receipt_count: Int}

proc valid_at(value: Str) -> Result[Bool, Error] {
  return false unless rx"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[.][0-9]{3}Z$".matches(value)
  let year = value[0..4] as Int
  let month = value[5..7] as Int
  let day = value[8..10] as Int
  let hour = value[11..13] as Int
  let minute = value[14..16] as Int
  let second = value[17..19] as Int
  time.from_calendar(year, month, day, hour:, minute:, second:, utc: true) is Ok(_)
}

proc validate_delivery(record: DeliveryRecord) {
  fail "invalid delivery record" unless rx"^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$".matches(record.id) and valid_at(record.at)
}

proc journal(file: Path) -> Result[List[Any], Error] {
  return [] unless file.exists(follow_symlinks: false)
  with root = fs.open_root(file.parent())? {
    let name: RelPath = fp"{file.name()}".require()?
    let text = root.read_regular(name, max_bytes: 4MiB)?.data as Str
    fail "incomplete alert outbox" if !text.is_empty() and !text.ends_with("\n")
    var records = []
    for line in text.split("\n") {
      continue when line.is_empty()
      fail "too many records" if records.len() >= 10000
      records += [json.decode(line)?]
    }
    records
  }?
}

proc reconstruct_inner(dir: Path) -> Result[Reconstruction, Error] {
  var delivered: Set[Str] = set.empty()
  let receipts = journal(dir / "runner-delivered.jsonl")?
  for raw in receipts {
    let receipt = raw.require_exact(DeliveryRecord)?
    validate_delivery(receipt)
    delivered = delivered.add(receipt.id)
  }
  var opened = []
  var pending: List[PendingAlert] = []
  var used_ids = delivered
  let alerts = journal(dir / "alerts.jsonl")?
  for raw in alerts {
    let alert = raw.require(Alert)?
    if alert.transition == .Open {
      if !(alert.condition in opened) { opened += [alert.condition] }
    } else {
      opened = [condition for condition in opened if condition != alert.condition]
    }
    if alert.delivery == .Pending {
      let runner: Runner = alert.condition.require()?
      let detail = raw.require(DeliveryRecord)?
      validate_delivery(detail)
      used_ids = used_ids.add(detail.id)
      if !(detail.id in delivered) {
        pending += [PendingAlert(...detail, condition: runner, transition: alert.transition)]
      }
    }
  }
  Reconstruction(snapshot: Snapshot(open: opened, pending:), used_ids:, alert_count: alerts.len(), receipt_count: receipts.len())
}

proc read_state(dir: Path) -> Result[Reconstruction, Error] {
  if let Ok(state) = reconstruct_inner(dir) {
    Ok(state)
  } else {
    fail "invalid or unreadable outbox"
  }
}

## Reconstruct a snapshot without writing journals or exposing invalid input in errors.
export proc reconstruct(dir: Path) -> Result[Snapshot, Error] {
  Ok(read_state(dir)?.snapshot)
}

## Append a change to the local outbox.
## Delivery only marks runner alerts pending; this operation sends nothing.
export proc transition(dir: Path, condition: Str, failed: Bool, runner_delivery: Bool, at: Str, id: Str?) -> Result[Unit, Error] {
  guard dir.exists(follow_symlinks: false) and dir.is_dir() else { fail "invalid outbox directory" }
  let lock = fs.lock(dir)?
  defer fs.unlock(lock)
  let before = read_state(dir)?
  return when condition in before.snapshot.open == failed
  fail "invalid alert time" unless valid_at(at)
  let runner: Result[Runner, Error] = condition.require()
  let pending = runner_delivery and runner is Ok(_)
  let action: Transition = if failed { .Open } else { .Resolve }
  var delivery: Delivery = .Unconfigured
  var record: Map[Any] = {at, condition, transition: action, delivery}
  if pending {
    guard let value = id else { fail "missing alert id" }
    validate_delivery(DeliveryRecord(id: value, at:))
    fail "alert id already used" if value in before.used_ids
    delivery = .Pending
    record = {at, condition, transition: action, delivery, id: value}
  }
  fail "too many records" if before.alert_count >= 10000
  let line = json.encode(record)? + "\n"
  append(dir, "alerts.jsonl", line)
}

proc append(dir: Path, name: Str, line: Str) {
  let file = dir / name
  let size = line.byte_len()
  fail "outbox too large" if size > 4MiB
  if !file.exists(follow_symlinks: false) {
    with temporary = fs.tempdir_in(dir)? {
      temporary.write_atomic(p"initial", "", mode: 0o600)
      (temporary.host_path()? / "initial").hardlink(at: file)
    }
  }
  let handle = fs.open_file(file)?
  defer handle.close()
  let old_size = handle.size()?
  fail "outbox too large" if old_size > 4MiB - size
  let written = handle.write_at(old_size as UInt, line)
  if let Err(problem) = written {
    handle.resize(old_size as UInt)
    handle.sync()
    return Err(problem)
  }
  let synced = handle.sync()
  if let Err(problem) = synced {
    handle.resize(old_size as UInt)
    handle.sync()
    return Err(problem)
  }
  let directory_synced = fs.fsync(dir)
  if let Err(problem) = directory_synced {
    handle.resize(old_size as UInt)
    handle.sync()
    return Err(problem)
  }
  Ok()
}

## Apply injected delivery outcomes to pending alerts without sending them.
export proc flush(dir: Path, outcomes: List[DeliveryOutcome], at: Str) -> Result[Bool, Error] {
  guard dir.exists(follow_symlinks: false) and dir.is_dir() else { fail "invalid outbox directory" }
  let lock = fs.lock(dir)?
  defer fs.unlock(lock)
  let state = read_state(dir)?
  var count = state.receipt_count
  for index in range(state.snapshot.pending.len()) {
    fail "missing delivery outcome" if index >= outcomes.len()
    return false if outcomes[index] == .Failure
    let alert = state.snapshot.pending[index]
    let receipt = DeliveryRecord(id: alert.id, at:)
    validate_delivery(receipt)
    fail "too many records" if count >= 10000
    append(dir, "runner-delivered.jsonl", json.encode(receipt)? + "\n")
    count += 1
  }
  Ok(true)
}

## Record the outcome of one delivery attempt for the first pending runner alert.
## A failed attempt leaves the record pending; a success appends its receipt.
export proc complete(dir: Path, succeeded: Bool, at: Str) -> Result[Bool, Error] {
  guard dir.exists(follow_symlinks: false) and dir.is_dir() else { fail "invalid outbox directory" }
  let lock = fs.lock(dir)?
  defer fs.unlock(lock)
  let state = read_state(dir)?
  if state.snapshot.pending.is_empty() { return Ok(true) }
  if !succeeded { return Ok(false) }
  let alert = state.snapshot.pending[0]
  let receipt = DeliveryRecord(id: alert.id, at: at)
  validate_delivery(receipt)
  fail "too many records" if state.receipt_count >= 10000
  append(dir, "runner-delivered.jsonl", json.encode(receipt)? + "\n")
  Ok(true)
}
