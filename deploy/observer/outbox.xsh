##! Read-only reconstruction of bounded, offline observer journals.
##! Unknown JSON fields are ignored, but pending output is projected to the
##! delivery fields only. Dates outside canonical UTC milliseconds fail closed.

enum Transition: Str { Open = "open", Resolve = "resolve" }
enum Delivery: Str { Pending = "pending", Unconfigured = "unconfigured" }
enum Runner: Str { Primary = "smolrunners", Worker = "smolrunners-worker" }
type Alert = {condition: Str, transition: Str, delivery: Str}
type DeliveryRecord = {id: Str, at: Str}
type PendingAlert = {id: Str, at: Str, condition: Runner, transition: Transition}
type Snapshot = {open: List[Str], pending: List[PendingAlert]}

pure valid_id(value: Str) -> Bool {
  return false when value.byte_len() != 36
  for i in range(36) {
    let byte = value.byte_at(i) ?? 0
    if i in [8, 13, 18, 23] {
      return false unless byte == 45
    } else {
      return false unless (byte >= 48 and byte <= 57) or (byte >= 97 and byte <= 102)
    }
  }
  true
}

proc valid_at(value: Str) -> Result[Bool, Error] {
  return false when value.byte_len() != 24
  for i in range(24) {
    let byte = value.byte_at(i) ?? 0
    if i in [4, 7] {
      return false unless byte == 45
    } else if i == 10 {
      return false unless byte == 84
    } else if i in [13, 16] {
      return false unless byte == 58
    } else if i == 19 {
      return false unless byte == 46
    } else if i == 23 {
      return false unless byte == 90
    } else {
      return false unless byte >= 48 and byte <= 57
    }
  }
  let year = value[0..4] as Int
  let month = value[5..7] as Int
  let day = value[8..10] as Int
  let hour = value[11..13] as Int
  let minute = value[14..16] as Int
  let second = value[17..19] as Int
  time.from_calendar(year, month, day, hour:, minute:, second:, utc: true) is Ok(_)
}

proc validate_delivery(record: DeliveryRecord) {
  fail "invalid delivery record" unless valid_id(record.id) and valid_at(record.at)
}

# A positioned read bounds allocation even if the file grows after opening.
proc journal(file: Path) -> Result[List[Any], Error] {
  return [] unless file.exists(follow_symlinks: false)
  with handle = fs.open_file(file, writable: false)? {
    let data = handle.read_at(0, 4194305)?
    fail "journal too large" if data.len() > 4194304
    let text = data as Str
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
    let transition: Transition = alert.transition.require()?
    let delivery: Delivery = alert.delivery.require()?
    if transition == .Open {
      if !(alert.condition in opened) { opened += [alert.condition] }
    } else {
      opened = [condition for condition in opened if condition != alert.condition]
    }
    if delivery == .Pending {
      let runner: Runner = alert.condition.require()?
      let detail = raw.require(DeliveryRecord)?
      validate_delivery(detail)
      if !(detail.id in delivered) {
        pending += [PendingAlert(...detail, condition: runner, transition:)]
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
