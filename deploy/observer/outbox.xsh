##! Read-only reconstruction of bounded, offline observer journals.
##! Unknown JSON fields are ignored, but pending output is projected to the
##! delivery fields only. Dates outside canonical UTC milliseconds fail closed.

enum Transition: Str { Open = "open", Resolve = "resolve" }
enum Delivery: Str { Pending = "pending", Unconfigured = "unconfigured" }
enum Runner: Str { Primary = "smolrunners", Worker = "smolrunners-worker" }
type Alert = {condition: Str, transition: Transition, delivery: Delivery}
type DeliveryRecord = {id: Str, at: Str}
type PendingAlert = {id: Str, at: Str, condition: Runner, transition: Transition}
type Snapshot = {open: List[Str], pending: List[PendingAlert]}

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

proc reconstruct_inner(dir: Path) -> Result[Snapshot, Error] {
  var delivered: Set[Str] = set.empty()
  for raw in journal(dir / "runner-delivered.jsonl")? {
    let receipt = raw.require_exact(DeliveryRecord)?
    validate_delivery(receipt)
    delivered = delivered.add(receipt.id)
  }
  var opened = []
  var pending: List[PendingAlert] = []
  for raw in journal(dir / "alerts.jsonl")? {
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
      if !(detail.id in delivered) {
        pending += [PendingAlert(...detail, condition: runner, transition: alert.transition)]
      }
    }
  }
  Snapshot(open: opened, pending:)
}

## Reconstruct a snapshot without writing journals or exposing invalid input in errors.
export proc reconstruct(dir: Path) -> Result[Snapshot, Error] {
  if let Ok(snapshot) = reconstruct_inner(dir) {
    Ok(snapshot)
  } else {
    fail "invalid or unreadable outbox"
  }
}

cli main(dir: Path) {
  print (json.encode(reconstruct(dir)?)?)
}
