##! Environment configuration for the Stats server.

const DEFAULT_LISTEN = "127.0.0.1:18791"
## Database file name inside `STATS_DATA_DIR`.
export const DATABASE_FILE = "stats.sqlite"
const RELEASE = rx"\A[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}\z"
const SOURCE_COMMIT = rx"\A[a-f0-9]{7,64}\z"
const V4 = rx"\A([0-9.]+):([0-9]{1,5})\z"
const V6 = rx"\A\[([0-9a-fA-F:.]+)\]:([0-9]{1,5})\z"

## A configuration violation reported as `stats: MESSAGE` with exit status 2.
export error ConfigError = Invalid
## Transport selected by `STATS_LISTEN`.
export enum ListenKind { Tcp, Unix }
## One listener address: TCP host and port, or a Unix socket path.
export type Listen = {kind: ListenKind, host: Str, port: Int, path: Path?}
## Authentication mode.
export enum AuthKind { Tailscale, Gateway }
## Authentication mode and, in gateway mode, its shared secret.
export type Auth = {kind: AuthKind, secret: Str}
## Validated server settings.
export type Config = {source_commit: Str?, release: Str?, auth: Auth, data_dir: Path, database_path: Path, listen: Listen}

pure invalid(message: Str) -> ConfigError {
  ConfigError.Invalid(message)
}

pure lookup(env_map: Map[Str], name: Str) -> Str? {
  if name in env_map { env_map.get(name) ?? "" } else { null }
}

pure quoted(text: Str) -> Str {
  json.encode(text) ?? f"\"{text}\""
}

## Installation database inside a data directory.
export pure database_file(data_dir: Path) -> Path { data_dir / DATABASE_FILE }

## Validate and resolve `STATS_DATA_DIR`.
export proc data_directory(env_map: Map[Str]) -> Result[Path, ConfigError] {
  guard let raw = lookup(env_map, "STATS_DATA_DIR") else { return Err(invalid("STATS_DATA_DIR is required")) }
  return Err(invalid("STATS_DATA_DIR is required")) when raw == ""
  let resolved = match path.absolute(fp"{raw}") {
    Ok(value) => value.normalize()
    Err(_) => { return Err(invalid(f"STATS_DATA_DIR {raw} does not exist")) }
  }
  let kind = match resolved.kind() {
    Ok(value) => value
    Err(_) => null
  }
  guard let entry_kind = kind else { return Err(invalid(f"STATS_DATA_DIR {resolved.display()} does not exist")) }
  return Err(invalid(f"STATS_DATA_DIR {resolved.display()} is not a directory")) when entry_kind != "dir"
  Ok(resolved)
}

proc unix_listen(socket_text: Str) -> Result[Listen, ConfigError] {
  let socket = fp"{socket_text}"
  return Err(invalid(f"STATS_LISTEN unix path must be absolute, got {quoted(socket_text)}")) unless socket_text.starts_with("/")
  let directory = socket.parent()
  let kind = match directory.kind() {
    Ok(value) => value
    Err(_) => null
  }
  return Err(invalid(f"STATS_LISTEN socket directory {directory.display()} does not exist")) unless kind == "dir"
  Ok(Listen(kind: .Unix, host: "", port: 0, path: socket))
}

pure valid_ipv4(host: Str) -> Bool {
  let parts = host.split(".")
  return false when parts.len() != 4
  for part in parts {
    return false when part == "" or part.delete("0123456789") != ""
    guard let value = part.parse_int() else { return false }
    return false when value < 0 or value > 255
  }
  true
}

pure valid_ipv6(host: Str) -> Bool {
  guard let parsed = net.parse_url(f"http://[{host}]/") else { return false }
  parsed.scheme == "http" and parsed.host != null
}

proc tcp_listen(text: Str) -> Result[Listen, ConfigError] {
  let bad = invalid(f"STATS_LISTEN must be IPV4:PORT, [IPV6]:PORT, or unix:/absolute/path.sock, got {quoted(text)}")
  let v6 = V6.captures(text)
  let v4 = if v6.is_empty() { V4.captures(text) } else { [] }
  return Err(bad) when v6.is_empty() and v4.is_empty()
  let host = if !v6.is_empty() { v6[1] } else { v4[1] }
  let port_text = if !v6.is_empty() { v6[2] } else { v4[2] }
  let valid_host = if !v6.is_empty() { valid_ipv6(host) } else { valid_ipv4(host) }
  return Err(bad) unless valid_host
  guard let port = port_text.parse_int() else { return Err(bad) }
  return Err(bad) when port < 0 or port > 65535
  Ok(Listen(kind: .Tcp, host:, port:, path: null))
}

proc parse_listen(env_map: Map[Str]) -> Result[Listen, ConfigError] {
  let raw = lookup(env_map, "STATS_LISTEN") ?? ""
  let text = if raw == "" { DEFAULT_LISTEN } else { raw }
  if text.starts_with("unix:") { return unix_listen(text[5..]) }
  tcp_listen(text)
}

proc parse_auth(env_map: Map[Str]) -> Result[Auth, ConfigError] {
  let mode = lookup(env_map, "STATS_AUTH") ?? ""
  return Err(invalid("STATS_AUTH is required: tailscale or gateway")) when mode == ""
  if mode == "tailscale" { return Ok(Auth(kind: .Tailscale, secret: "")) }
  return Err(invalid("STATS_AUTH must be tailscale or gateway")) when mode != "gateway"
  let file_text = lookup(env_map, "STATS_GATEWAY_SECRET_FILE") ?? ""
  return Err(invalid("STATS_GATEWAY_SECRET_FILE is required in gateway mode")) when file_text == ""
  let secret = match fp"{file_text}".read_text() {
    Ok(value) => value.trim()
    Err(_) => { return Err(invalid("STATS_GATEWAY_SECRET_FILE cannot be read")) }
  }
  return Err(invalid("STATS_GATEWAY_SECRET_FILE must contain a nonempty single-line secret")) when secret == "" or "\r" in secret or "\n" in secret
  Ok(Auth(kind: .Gateway, secret:))
}

proc parse_commit(env_map: Map[Str]) -> Result[Str?, ConfigError] {
  guard let value = lookup(env_map, "STATS_SOURCE_COMMIT") else { return Ok(null) }
  return Err(invalid("STATS_SOURCE_COMMIT must be a lowercase hexadecimal commit identifier")) unless SOURCE_COMMIT.matches(value)
  Ok(value)
}

proc parse_release(env_map: Map[Str]) -> Result[Str?, ConfigError] {
  guard let value = lookup(env_map, "APPLICATION_EVENTS_RELEASE") else { return Ok(null) }
  return Err(invalid("APPLICATION_EVENTS_RELEASE is invalid")) unless RELEASE.matches(value)
  Ok(value)
}

## Validate process environment values as the Node release does.
export proc parse(env_map: Map[Str]) -> Result[Config, ConfigError] {
  let data_dir = data_directory(env_map)?
  let listen = parse_listen(env_map)?
  let auth = parse_auth(env_map)?
  let source_commit = parse_commit(env_map)?
  let release = parse_release(env_map)?
  Ok(Config(source_commit:, release:, auth:, data_dir:, database_path: database_file(data_dir), listen:))
}

## Build a plain string map from the current process environment.
export proc environment() [env, error] -> Result[Map[Str], Error] {
  var values: Map[Str] = {}
  for entry in env.list()? {
    values[entry.name] = entry.value
  }
  Ok(values)
}

## Read and validate configuration from the current process environment.
export proc load() [env, fs, error] -> Result[Config, Error] {
  let values = environment()?
  match parse(values) {
    Ok(config) => Ok(config)
    Err(problem) => Err(error.failure(problem.message))
  }
}
