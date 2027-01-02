##! Aggregate Stats health from installation probes and the native metrics store.
use transport

const RELEASE = rx"\A[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}\z"
type RoundRow = {completed_at_ms: Int}
type Check = {status: Str, detail: Str?}

## Build the aggregate health response for an opened installation and optional metrics database.
export proc response(installation_db: SqliteDb, metrics_db: SqliteDb?, now_ms: Int, release: Str? = null) -> Result[transport.Response, Error] {
  if let value = release {
    fail "invalid health release" unless RELEASE.matches(value)
  }
  var last_round: Int? = null
  var installation = Check(status: "ok", detail: null)
  match sqlite.rows(installation_db, "SELECT completed_at_ms FROM service_probe_round WHERE id = 1") {
    Ok(raw) => {
      match raw.require(List[RoundRow]) {
        Ok(rows) => {
          if !rows.is_empty() {
            let value = rows[0].completed_at_ms
            if value < -9007199254740991 or value > 9007199254740991 {
              installation = Check(status: "down", detail: "invalid response")
            } else {
              last_round = value
            }
          }
        }
        Err(_) => { installation = Check(status: "down", detail: "invalid response") }
      }
    }
    Err(_) => { installation = Check(status: "down", detail: "unavailable") }
  }
  var metrics = Check(status: "ok", detail: null)
  if let store = metrics_db {
    match sqlite.rows(store, "SELECT at_ms FROM native_runtime_samples LIMIT 1") {
      Ok(_) => {}
      Err(_) => { metrics = Check(status: "down", detail: "unavailable") }
    }
  } else {
    metrics = Check(status: "down", detail: "unavailable")
  }
  var probes = Check(status: "ok", detail: null)
  var stale = last_round == null
  if let value = last_round {
    if now_ms - value > 180000 { stale = true }
  }
  if stale {
    probes = Check(status: "degraded", detail: "probe round stale")
  }
  var overall = "ok"
  if installation.status == "down" or metrics.status == "down" {
    overall = "down"
  } else if probes.status == "degraded" {
    overall = "degraded"
  }
  let release_json = if let value = release { ",\"release\":" + json.encode(value)? } else { "" }
  let installation_json = check_json(installation)?
  let metrics_json = check_json(metrics)?
  let probes_json = check_json(probes)?
  let body = f"{{\"status\":{json.encode(overall)?},\"service\":\"stats\"{release_json},\"checks\":{{\"installation\":{installation_json},\"metrics\":{metrics_json},\"probes\":{probes_json}}}}}"
  Ok(transport.Response(status: if overall == "down" { 503 } else { 200 }, media: "application/json", body: bytes.from_text(body), retry_after_seconds: null, cache_control: "no-store"))
}

pure check_json(check: Check) -> Result[Str, Error] {
  let detail = if let value = check.detail { ",\"detail\":" + json.encode(value)? } else { "" }
  Ok("{\"status\":" + json.encode(check.status)? + detail + "}")
}
