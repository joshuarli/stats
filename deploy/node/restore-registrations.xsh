#!/usr/bin/env xsh
##! Restore host and service registrations from SHA-256 verifiers and record RESET.json.
##! Requires an xsh runtime with embedded SQLite. Never accepts plaintext tokens.

type CountRow = {n: Int}
type RestoredHost = {hostId: Str, name: Str}
type Restored = {hosts: List[RestoredHost], services: List[Str], unusableTokens: List[Str]}
type Marker = {
  schemaVersion: Int,
  kind: Str,
  at: Str,
  reason: Str,
  hosts: List[RestoredHost],
  services: List[Str],
  unusableTokens: List[Str],
}

const USAGE = "usage: restore-registrations.xsh DATA_DIR REGISTRATIONS.json REASON"
const MARKER_ORDER = ["schemaVersion", "kind", "at", "reason", "hosts", "services", "unusableTokens"]

proc host_id_valid(value: Str) -> Bool {
  rx"^h_[0-9a-f]{32}$".matches(value)
}

proc name_valid(value: Str) -> Bool {
  rx"^[a-z][a-z0-9-]{0,31}$".matches(value)
}

proc verifier_valid(value: Str) -> Bool {
  rx"^[0-9a-f]{64}$".matches(value)
}

proc optional_str(map: Map[Any], key: Str) -> Str? {
  if !(key in map) {
    return null
  }
  match map.get(key) {
    Ok(value) => match value.require(Str) {
      Ok(text) => text
      Err(_) => null
    }
    Err(_) => null
  }
}

proc optional_time(map: Map[Any], key: Str, fallback: Int) -> Result[Int, Error] {
  if !(key in map) {
    return Ok(fallback)
  }
  let value = map.get(key)?
  if value == null {
    return Ok(fallback)
  }
  return Ok(value.require(Int)?)
}

proc unusable() -> Result[Str, Error] {
  let raw = random.secure_bytes(32)?
  return Ok(hash.sha256(bytes.from_text(raw.hex())).hex())
}

proc apply(db: SqliteDb, root: Map[Any], now: Int) -> Result[Restored, Error] {
  let hosts_raw = root.get("hosts")?.require(List[Any])?
  let services_raw = root.get("services")?.require(List[Any])?
  for table in ["hosts", "services"] {
    let found = sqlite.rows(db, "SELECT name FROM sqlite_master WHERE type='table' AND name=?", [table])?
    if found.is_empty() {
      fail f"table {table} is missing; start the server once to create the schema"
    }
  }
  let host_count = sqlite.rows(db, "SELECT count(*) AS n FROM hosts")?.require(List[CountRow])?
  let service_count = sqlite.rows(db, "SELECT count(*) AS n FROM services")?.require(List[CountRow])?
  if host_count[0].n != 0 or service_count[0].n != 0 {
    fail "the installation already has registrations"
  }
  var restored_hosts: List[RestoredHost] = []
  var restored_services: List[Str] = []
  var unusable_tokens: List[Str] = []
  for item in hosts_raw {
    let host = item.require(Map[Any])?
    let host_id = optional_str(host, "hostId") ?? ""
    let host_name = optional_str(host, "name") ?? ""
    let token_sha = optional_str(host, "tokenSha256") ?? ""
    if !host_id_valid(host_id) or !name_valid(host_name) or !verifier_valid(token_sha) {
      fail f"invalid host registration {host_name}"
    }
    let created_at = optional_time(host, "createdAtMs", now)?
    let _ = db.execute(
      "INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)",
      [host_id, host_name, token_sha, created_at],
    )?
    restored_hosts += [RestoredHost(hostId: host_id, name: host_name)]
  }
  for item in services_raw {
    let service = item.require(Map[Any])?
    let service_name = optional_str(service, "name") ?? ""
    let host_ids_field = service.get("hostIds") ?? null
    var host_ids: List[Str] = []
    var valid = name_valid(service_name)
    if host_ids_field == null {
      valid = false
    } else {
      match host_ids_field.require(List[Any]) {
        Ok(items) => {
          for id_item in items {
            match id_item.require(Str) {
              Ok(id) => {
                host_ids += [id]
                if !host_id_valid(id) {
                  valid = false
                }
              }
              Err(_) => {
                valid = false
              }
            }
          }
        }
        Err(_) => {
          valid = false
        }
      }
    }
    if !valid {
      fail f"invalid service registration {service_name}"
    }
    for key in ["deployTokenSha256", "ingestTokenSha256"] {
      if key in service {
        let value = optional_str(service, key)
        if value == null or !verifier_valid(value) {
          fail f"invalid {key} for {service_name}"
        }
      }
    }
    let deploy = optional_str(service, "deployTokenSha256")
    let ingest = optional_str(service, "ingestTokenSha256")
    if deploy == null {
      unusable_tokens += [f"{service_name}:deploy"]
    }
    if ingest == null {
      unusable_tokens += [f"{service_name}:ingest"]
    }
    let token_hash = deploy ?? unusable()?
    let health_url = optional_str(service, "healthUrl")
    let unit = optional_str(service, "unit")
    let created_at = optional_time(service, "createdAtMs", now)?
    let _ = db.execute(
      "INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?)",
      [service_name, token_hash, ingest, json.encode(host_ids)?, health_url, unit, created_at],
    )?
    restored_services += [service_name]
  }
  db.commit()?
  return Ok(Restored(hosts: restored_hosts, services: restored_services, unusableTokens: unusable_tokens))
}

proc main() -> Result[Int, Error] {
  if args.len() < 3 or args[0] == "" or args[1] == "" or args[2] == "" {
    eprint $USAGE
    return 2
  }
  let data_dir = Path(args[0])
  let input = Path(args[1])
  let reason = args[2]
  let decoded = json.read(input)?
  let root = decoded.require(Map[Any])?
  let now = time.now()
  let database = data_dir / "stats.sqlite"
  let db = match sqlite.open(database, busy_timeout: 0ms) {
    Ok(open_db) => open_db
    Err(error) => {
      eprint f"restore-registrations: {error.message}"
      return 1
    }
  }
  defer {
    if db.in_transaction() ?? false {
      let _ = db.rollback()
    }
    let _ = db.close()
  }
  let locked = match sqlite.rows(db, "PRAGMA locking_mode = EXCLUSIVE") {
    Ok(_) => match db.begin(mode: .Immediate) {
      Ok(_) => true
      Err(_) => false
    }
    Err(_) => false
  }
  if !locked {
    eprint "restore-registrations: the database is in use; stop the server first"
    return 2
  }
  let restored = match apply(db, root, now) {
    Ok(result) => result
    Err(error) => {
      let _ = db.rollback()
      eprint f"restore-registrations: {error.message}"
      return 1
    }
  }
  let marker = Marker(
    schemaVersion: 1,
    kind: "installation-reset",
    at: time.format_ms(now, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)?,
    reason: reason,
    hosts: restored.hosts,
    services: restored.services,
    unusableTokens: restored.unusableTokens,
  )
  let marker_path = data_dir / "RESET.json"
  let text = json.encode(marker, pretty: true, field_order: MARKER_ORDER)? + "\n"
  with file = fs.open_file(marker_path, writable: true, create: true, exclusive: true)? {
    marker_path.chmod(0o600)?
    file.write_at(0, text)?
    file.sync()?
  }
  fs.sync_path(data_dir)?
  print (json.encode(marker, field_order: MARKER_ORDER)?)
  return 0
}

match main() {
  Ok(code) => exit code
  Err(error) => {
    eprint f"restore-registrations: {error.message}"
    exit 1
  }
}
