##! The agent's configuration and token files, read with the Rust agent's rules.
use parse
use collector
use services

const HOST = rx"\Ah_[0-9a-f]{32}\z"
const TOKEN = rx"\Anft_[A-Za-z0-9_-]{43}\z"
const SERVICE = rx"\A[a-z][a-z0-9-]{0,31}\z"
const ENDPOINT = rx"\A(?:https://|http://(?:127\.0\.0\.1|localhost|\[::1\]):)[^@?#\s]+\z"
## Every metric family a configuration can name; all are collected by default.
export const FAMILIES = ["cpu", "load", "mem", "uptime", "disks", "nets", "psi", "filesystems", "block", "gpu", "power", "services"]
const BASE = ["cpu", "load", "mem", "uptime"]

type Service = {name: Str, unit: Str}
type File = {
  endpoint: Str, hostId: Str, tokenFile: Str, sampleIntervalMs: Int?, uploadIntervalMs: Int?, maxQueueSamples: Int?,
  requestTimeoutMs: Int?, includeVirtualInterfaces: Bool?, includeVirtualFilesystems: Bool?, families: List[Str]?, services: List[Service]?,
}

## A validated configuration.
export type Config = {
  endpoint: Str, host: Str, token_file: Path, sample_ms: Int, upload_ms: Int, queue: Int, timeout_ms: Int, scope: collector.Scope,
}

proc owner_text(path: Path, limit: Int) [fs, process, error] -> Result[Str, Error] {
  let name: RelPath = fp"{path.name()}".require()?
  let file = fs.open_root(path.parent())?.read_regular(name, max_bytes: limit)?
  fail f"{path}: not owned by the running user" if file.uid != applet.current_euid()
  fail f"{path}: readable or writable by others; it must be owner-only" if file.mode % 64 != 0
  guard let text = file.data.utf8() else { fail f"{path}: not UTF-8" }
  Ok(text)
}

pure bounded(name: Str, value: Int?, fallback: Int, low: Int, high: Int) -> Result[Int, Error] {
  let chosen = value ?? fallback
  fail f"{name} must be between {low} and {high}" if chosen < low or chosen > high
  Ok(chosen)
}

pure service_cgroups(units: List[Service]) -> Result[List[services.ServiceCgroup], Error] {
  fail "services lists at most 16 services" if units.len() > 16
  var services: List[services.ServiceCgroup] = []
  for entry in units {
    fail f"service name {entry.name} must be 1-32 lowercase letters, digits, or hyphens, starting with a letter" if !SERVICE.matches(entry.name)
    fail f"service {entry.name} is listed twice" if services |> any { |known| known.name == entry.name }
    let cgroup = parse.unit_cgroup(entry.unit)
    fail f"service {entry.name} unit {entry.unit} must be a systemd .service unit, a container .scope, or an openrc.<name> cgroup" if cgroup == null
    services += [services.ServiceCgroup(name: entry.name, cgroup:)]
  }
  Ok(services)
}

pure family_names(names: List[Str]) -> Result[List[Str], Error] {
  var known: List[Str] = []
  for name in names {
    fail f"families does not know {name}" if name not in FAMILIES
    fail f"families lists {name} twice" if name in known
    known += [name]
  }
  fail "families must include at least one of cpu, load, mem, and uptime" unless known |> any { |name| name in BASE }
  Ok(known)
}

## Validates configuration text; a relative token file is resolved against `directory`.
export pure decode(text: Str, directory: Path) -> Result[Config, Error] {
  let file = json.decode(text)?.require_exact(File)?
  fail "hostId must be h_ followed by 32 lowercase hex characters" if !HOST.matches(file.hostId)
  let endpoint = rx"/+\z".replace(file.endpoint, with: "")
  fail "endpoint must be https, or loopback http for local tests" if !ENDPOINT.matches(endpoint)
  fail "tokenFile must not be empty" if file.tokenFile == ""
  Ok(Config(
    endpoint:, host: file.hostId, token_file: if file.tokenFile.starts_with("/") { Path(file.tokenFile) } else { directory / file.tokenFile },
    sample_ms: bounded("sampleIntervalMs", file.sampleIntervalMs, 15000, 15000, 3600000)?,
    upload_ms: bounded("uploadIntervalMs", file.uploadIntervalMs, 30000, 10000, 3600000)?,
    queue: bounded("maxQueueSamples", file.maxQueueSamples, 16, 1, 256)?,
    timeout_ms: bounded("requestTimeoutMs", file.requestTimeoutMs, 10000, 100, 30000)?,
    scope: collector.Scope(
      families: family_names(file.families ?? FAMILIES)?, services: service_cgroups(file.services ?? [])?,
      virtual_interfaces: file.includeVirtualInterfaces ?? false, virtual_filesystems: file.includeVirtualFilesystems ?? false,
    ),
  ))
}

## Reads a private configuration file.
export proc load(path: Path) [fs, process, error] -> Result[Config, Error] { decode(owner_text(path, 65536)?, path.parent()) }

## Reads a private host token.
export proc token(path: Path) [fs, process, error] -> Result[Str, Error] {
  let text = owner_text(path, 256)?.trim()
  fail f"{path}: token must be nft_ followed by 43 base64url characters" if !TOKEN.matches(text)
  Ok(text)
}
