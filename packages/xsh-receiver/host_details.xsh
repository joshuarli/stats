##! Read the latest sample or system facts after gateway authentication.
use host_list
use maintenance
use transport

const HOST = rx"\Ah_[0-9a-f]{32}\z"

type SampleRow = {payload: Str, received_at_ms: Int, valid: Int}
type SystemRow = {payload: Str, reported_at_ms: Int, valid: Int}
type HostRow = {collection: Str?, retired_at_ms: Int?, retired_reason: Str?}

pure answer(status: Int, body: Str) -> transport.Response {
  transport.Response(status:, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null)
}

proc read_details(db: SqliteDb, host: Str, system: Bool) -> Result[transport.Response, Error] {
  db.begin()
  defer { if db.in_transaction() { db.rollback() } }
  maintenance.check(db, false)
  let id = json.encode(host)?
  if system {
    let rows = sqlite.rows(db, "SELECT payload, reported_at_ms, json_valid(payload) AS valid FROM host_system WHERE host_id = ?", [host])?.require(List[SystemRow])?
    if rows.is_empty() {
      db.commit()
      return answer(404, r"""{"error":{"code":"not_found","message":"no system details for host"}}""")
    }
    let row = rows[0]
    fail "invalid system payload" unless row.valid == 1
    let body = f"""{{"hostId":{id},"reportedAtMs":{row.reported_at_ms},"system":{row.payload}}}"""
    db.commit()
    return answer(200, body)
  }
  let rows = sqlite.rows(db, "SELECT payload, received_at_ms, json_valid(payload) AS valid FROM samples WHERE host_id = ? ORDER BY at_ms DESC, received_at_ms DESC LIMIT 1", [host])?.require(List[SampleRow])?
  if rows.is_empty() {
    db.commit()
    return answer(404, r"""{"error":{"code":"not_found","message":"no samples for host"}}""")
  }
  let row = rows[0]
  fail "invalid sample payload" unless row.valid == 1
  let hosts = sqlite.rows(db, "SELECT collection, retired_at_ms, retired_reason FROM hosts WHERE host_id = ?", [host])?.require(List[HostRow])?
  var extra = ""
  if !hosts.is_empty() {
    let registered = hosts[0]
    if let raw = registered.collection {
      let limits = host_list.freshness_limits(host_list.parse_settings(raw)?)
      let stale = limits.staleAfterMs
      let integral = stale.floor()?
      let encoded = if integral.float() == stale { f"{integral}" } else { json.encode(stale)? }
      extra += f""",\"staleAfterMs\":{encoded}"""
    }
    if let retired = registered.retired_at_ms {
      let reason = json.encode(registered.retired_reason ?? "")?
      extra += f""",\"retired\":{{\"atMs\":{retired},\"reason\":{reason}}}"""
    }
  }
  # Keep canonical stored payloads intact, including string-encoded u64 counters.
  let body = f"""{{"hostId":{id},"receivedAtMs":{row.received_at_ms},"sample":{row.payload}{extra}}}"""
  db.commit()
  answer(200, body)
}

## Read host details using a caller-opened connection.
export proc response_open(db: SqliteDb, host: Str, system: Bool) -> Result[transport.Response, Error] {
  fail "invalid host id" unless HOST.matches(host)
  let result = read_details(db, host, system)
  if result is Err(maintenance.Denied.Importing {..}) { let _ = result? }
  if let Ok(found) = result { Ok(found) } else { Ok(answer(500, r"""{"error":{"code":"internal","message":"internal error"}}""")) }
}

## Return the inner response for a canonical host ID; caller authenticates and dispatches.
export proc response(database: Path, host: Str, system: Bool) -> Result[transport.Response, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    response_open(db, host, system)?
  }?
}
