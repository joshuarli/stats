##! Store normalized host system facts.
use meter
use system_record

const CONTROL = rx"[\x00-\x1f\x7f-\x{9f}]"

pure valid_text(value: Str, max: Int) -> Bool {
  !value.is_empty() and value.count_chars() <= max and !CONTROL.matches(value)
}

## Write one normalized system row using the caller's database and transaction.
export proc write(db: SqliteDb, host_id: Str, received_at_ms: Int, facts: system_record.System, tally: SqliteDb? = null) -> Result[Unit, Error] {
  if !valid_text(facts.agent, 32) or !valid_text(facts.hostname, 64) or !valid_text(facts.kernel, 64) or !valid_text(facts.arch, 16) { fail "invalid system text" }
  if facts.os != null and !valid_text(facts.os, 128) { fail "invalid system os" }
  if facts.model != null and !valid_text(facts.model, 128) { fail "invalid system model" }
  if facts.threads < 1 or facts.threads > 4096 { fail "invalid system threads" }
  if facts.cores != null and (facts.cores < 1 or facts.cores > 4096) { fail "invalid system cores" }
  if facts.sockets != null and (facts.sockets < 1 or facts.sockets > 256) { fail "invalid system sockets" }
  if facts.max_mhz != null and (facts.max_mhz < 1 or facts.max_mhz > 100000) { fail "invalid system maximum frequency" }
  var cpu = "{"
  if facts.cores != null { cpu += f"\"cores\":{facts.cores}," }
  if facts.max_mhz != null { cpu += f"\"maxMhz\":{facts.max_mhz}," }
  if facts.model != null { cpu += "\"model\":" + json.encode(facts.model)? + "," }
  if facts.sockets != null { cpu += f"\"sockets\":{facts.sockets}," }
  cpu += f"\"threads\":{facts.threads}}}"
  var payload = "{\"agent\":" + json.encode(facts.agent)? + ",\"arch\":" + json.encode(facts.arch)? + ",\"cpu\":" + cpu + ",\"hostname\":" + json.encode(facts.hostname)? + ",\"kernel\":" + json.encode(facts.kernel)?
  if facts.os != null { payload += ",\"os\":" + json.encode(facts.os)? }
  payload += "}"
  let _ = meter.execute(db, tally, "INSERT OR REPLACE INTO host_system (host_id, reported_at_ms, payload) VALUES (?, ?, ?)", [host_id, received_at_ms, payload])?
}
