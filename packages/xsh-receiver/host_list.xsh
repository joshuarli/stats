##! Read the authenticated host roster from an already migrated database.
use collection
use maintenance
use transport

## A stored host row used to render roster entries.
export type Host = {host_id: Str, name: Str, created_at_ms: Int, revoked_at_ms: Int?, last_received_at_ms: Int?, last_rejected_at_ms: Int?, guest_of: Str?, collection: Str?, retired_at_ms: Int?, retired_reason: Str?}
type Count = {n: Int}
type Elapsed = {elapsed_ms: Int}
## Resolved collection settings stored with a host registration.
export type Settings = {sampleIntervalMs: Int, uploadIntervalMs: Int, requestTimeoutMs: Int, maxQueueSamples: Int, families: List[Str], profile: Str}
## Age thresholds for a collection profile, including fractional milliseconds.
export type Limits = {staleAfterMs: Float, offlineAfterMs: Float}
enum FreshnessState: Str { Unknown = "unknown", Awaiting = "awaiting-first-observation", Reporting = "reporting", Stale = "stale", Offline = "offline" }
type Freshness = {state: FreshnessState, reason: Str, staleAfterMs: Float, offlineAfterMs: Float}

## Compute the same upload tolerance for roster and latest sample responses.
export pure freshness_limits(settings: Settings) -> Limits {
  let sample = settings.sampleIntervalMs.float()
  let upload = settings.uploadIntervalMs.float()
  var tolerance = upload / 2.0
  if tolerance < sample { tolerance = sample }
  if tolerance < 15000.0 { tolerance = 15000.0 }
  if tolerance > 300000.0 { tolerance = 300000.0 }
  let stale = upload + tolerance
  let offline = 3.0 * upload + tolerance
  Limits(staleAfterMs: stale, offlineAfterMs: offline)
}

## Validate and decode the stored resolved collection settings.
export pure parse_settings(raw: Str) -> Result[Settings, Error] {
  let _ = collection.interval(raw)?
  json.decode(raw)?.require()
}

pure freshness(settings: Settings, host: Host, now_ms: Int) -> Freshness {
  let limits = freshness_limits(settings)
  let {staleAfterMs: stale, offlineAfterMs: offline, ..} = limits
  let {last_received_at_ms: received, last_rejected_at_ms: rejected, ..} = host
  let refused = rejected != null and (received == null or rejected > received) and now_ms.float() - rejected.float() <= stale
  var state: FreshnessState = .Unknown
  var reason = "the credential is revoked, so the host cannot report"
  if host.revoked_at_ms == null {
    if received == null {
      if refused {
        reason = "the host uploads, but every sample of its newest upload was refused; compare its clock with the receiver's"
      } else {
        state = .Awaiting
        reason = "no sample has been accepted from this host"
      }
    } else {
      let age = now_ms.float() - received.float()
      if age < -stale {
        reason = "the last receipt is later than the receiver's clock"
      } else if age <= stale {
        state = .Reporting
        reason = "a sample arrived within the registered upload interval and its tolerance"
      } else if refused {
        reason = "the host uploads, but every sample of its newest upload was refused; compare its clock with the receiver's"
      } else if age <= offline {
        state = .Stale
        reason = "an upload is overdue"
      } else {
        state = .Offline
        reason = "at least three uploads are overdue"
      }
    }
  }
  Freshness(state:, reason:, staleAfterMs: stale, offlineAfterMs: offline)
}

pure number_text(value: Float) -> Str {
  guard let whole = value.floor() else { return f"{value}" }
  if whole.float() == value { return f"{whole}" }
  f"{value}"
}

## Render one host summary in Node's field order, including retirement and profile fields.
export proc summary(db: SqliteDb, host: Host, now_ms: Int) -> Result[Str, Error] {
  let received = host.last_received_at_ms
  let retired = host.retired_at_ms != null
  let revoked = retired or host.revoked_at_ms != null
  let online = !revoked and received != null and now_ms.float() - received.float() <= 45000.0
  var fields = f"\"hostId\":{json.encode(host.host_id)?},\"name\":{json.encode(host.name)?},\"createdAtMs\":{json.encode(host.created_at_ms)?},\"revoked\":{json.encode(revoked)?},\"lastReceivedAtMs\":{json.encode(received)?}"
  if host.guest_of != null { fields += f",\"guestOf\":{json.encode(host.guest_of)?}" }
  if let at = host.retired_at_ms {
    fields += ",\"online\":false"
    if let raw = host.collection {
      let value = json.decode(raw)?
      fields += f",\"collection\":{json.encode(value)?}"
    }
    let reason = json.encode(host.retired_reason ?? "")?
    fields += f",\"retired\":{{\"atMs\":{at},\"reason\":{reason}}}"
    return Ok(f"{{{fields}}}")
  }
  if let raw = host.collection {
    let resolved = parse_settings(raw)?
    let value = json.decode(raw)?
    let fresh = freshness(resolved, host, now_ms)
    let elapsed = sqlite.rows(db, "SELECT elapsed_ms FROM samples WHERE host_id = ? ORDER BY at_ms DESC LIMIT 5", [host.host_id])?.require(List[Elapsed])?
    let intervals = [row.elapsed_ms for row in elapsed if row.elapsed_ms > 0] |> sort()
    let median = if intervals.is_empty() { null } else { intervals[intervals.len() / 2] }
    let freshness_text = f"{{\"state\":{json.encode(fresh.state)?},\"reason\":{json.encode(fresh.reason)?},\"staleAfterMs\":{number_text(fresh.staleAfterMs)},\"offlineAfterMs\":{number_text(fresh.offlineAfterMs)}}}"
    fields += f",\"online\":{json.encode(fresh.state == .Reporting)?},\"collection\":{json.encode(value)?},\"freshness\":{freshness_text},\"observedSampleIntervalMs\":{json.encode(median)?}"
  } else {
    fields += f",\"online\":{json.encode(online)?}"
  }
  Ok(f"{{{fields}}}")
}

## Render the roster on a caller-opened connection in one readable snapshot.
export proc response_open(db: SqliteDb, target: Str, now_ms: Int) -> Result[transport.Response, Error] {
  fail "unsupported host list target" unless target.split("?")[0] == "/api/v1/hosts"
  fail "unsafe host list clock" when now_ms < -9007199254740991 or now_ms > 9007199254740991
  defer { if db.in_transaction() { let _ = db.rollback() } }
  db.begin()
  maintenance.check(db, false)?
  let count = sqlite.rows(db, "SELECT count(*) AS n FROM hosts WHERE retired_at_ms IS NOT NULL")?.require(List[Count])?[0].n
  var last: Str? = null
  let items: List[Str] = collect {
    while true {
      let hosts = sqlite.rows(db, "SELECT host_id, name, created_at_ms, revoked_at_ms, last_received_at_ms, last_rejected_at_ms, guest_of, collection, retired_at_ms, retired_reason FROM hosts WHERE retired_at_ms IS NULL AND (? IS NULL OR host_id > ?) ORDER BY host_id LIMIT 128", [last, last])?.require(List[Host])?
      for host in hosts { yield summary(db, host, now_ms)? }
      break when hosts.len() < 128
      last = hosts[-1].host_id
    }
  }
  db.commit()
  let retired = if count == 0 { "" } else { f",\"retiredHosts\":{count}" }
  let body = f"{{\"hosts\":[{items.join(",")}]{retired}}}"
  Ok(transport.Response(status: 200, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null))
}

## Return the inner response; caller must authenticate and dispatch the canonical GET path.
export proc response(database: Path, target: Str, now_ms: Int) -> Result[transport.Response, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    response_open(db, target, now_ms)?
  }?
}
