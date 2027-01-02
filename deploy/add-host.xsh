#!/usr/bin/env xsh
##! Provision a host agent on macOS or Alpine/OpenRC Linux over SSH or locally.

proc die_signal(signal: Str) {
  let d = env.get_or("STATS_SCRATCH_DIR", "")?
  let parent = env.get_or("STATS_SCRATCH_PARENT", "")?
  if d != "" and parent != "" and d.starts_with(parent + "/") and d.count_chars() > parent.count_chars() + 1 {
    let _ = Path(d).remove()
  }
  let _ = process.set_signal_action(signal, "default")
  let _ = process.kill(process.current_pid()?, signal)
}

on SIGHUP [env, fs, process, error] { die_signal("HUP") }
on SIGINT [env, fs, process, error] { die_signal("INT") }
on SIGTERM [env, fs, process, error] { die_signal("TERM") }
e"STATS_SCRATCH_DIR" = ""
e"STATS_SCRATCH_PARENT" = ""

type RemoteResult = {ok: Bool, stdout: Str}
type ApiResult = {ok: Bool, stdout: Str}

proc exit_code(status: Status) -> Int {
  match status.shell_code() {
    Ok(code) => code
    Err(_) => 127
  }
}

proc die(name: Str, message: Str) {
  eprint f"{name}: {message}"
  exit 1
}

proc str_field(map: Map[Any], key: Str) -> Str? {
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

proc int_field(map: Map[Any], key: Str) -> Int? {
  if !(key in map) {
    return null
  }
  match map.get(key) {
    Ok(value) => match value.require(Int) {
      Ok(number) => number
      Err(_) => null
    }
    Err(_) => null
  }
}

proc map_field(map: Map[Any], key: Str) -> Result[Map[Any], Error] {
  if !(key in map) {
    fail f"missing {key}"
  }
  let value = map.get(key)?
  return Ok(value.require(Map[Any])?)
}

proc decode_map(text: Str) -> Result[Map[Any], Error] {
  let value = json.decode(text)?
  return Ok(value.require(Map[Any])?)
}

proc read_map(path: Path) -> Result[Map[Any], Error] {
  let value = json.read(path)?
  return Ok(value.require(Map[Any])?)
}

proc hosts_of(doc: Map[Any]) -> Result[List[Map[Any]], Error] {
  let raw = doc.get("hosts")?.require(List[Any])?
  var entries: List[Map[Any]] = []
  for item in raw {
    entries += [item.require(Map[Any])?]
  }
  return Ok(entries)
}

proc single_quote(value: Str) -> Str {
  return value.replace("'", with: "'\\''")
}

proc remote_wrapped(script: Str, marker: Str) -> Str {
  return "/bin/sh -c '" + single_quote(script) + "'; printf '\\n" + marker + "%s\\n' \"$?\" >&2"
}

proc marked(script: Str) -> Str {
  let marker = "__STATS_STATUS_" + f"{process.current_pid()?}" + "__"
  return remote_wrapped(script, marker)
}

proc parse_remote(stderr_text: Str, marker: Str) -> RemoteResult {
  let lines = stderr_text.lines()
  var last = ""
  if !lines.is_empty() {
    last = lines[lines.len() - 1]
  }
  var status = 255
  if last.starts_with(marker) {
    let rest = last[marker.count_chars()..]
    status = rest.parse_int() ?? 255
  }
  if status != 0 and !lines.is_empty() {
    var message_lines = lines[0..lines.len() - 1]
    let message = message_lines.join("\n")
    if message != "" {
      eprint $message
    }
  }
  return RemoteResult(ok: status == 0, stdout: "")
}

proc remote_exec(ssh_target: Str, ssh_opts: Str, script: Str, input: Bytes) -> RemoteResult {
  let marker = "__STATS_STATUS_" + f"{process.current_pid()?}" + "__"
  let wrapped = remote_wrapped(script, marker)
  var argv: List[Str] = []
  var target = "sh"
  if ssh_target == "local" {
    argv = ["sh", "-c", wrapped]
  } else {
    target = "ssh"
    argv = ["ssh"]
    for option in ssh_opts.fields() {
      argv += [option]
    }
    argv += ["--", ssh_target, wrapped]
  }
  let plan = process.command_argv(target, argv, stdin: input)
  let result = match process.capture(plan) {
    Ok(value) => value
    Err(_) => { return RemoteResult(ok: false, stdout: "") }
  }
  let stdout_text = result.stdout.utf8() ?? ""
  let stderr_text = result.stderr.utf8() ?? ""
  let lines = stderr_text.lines()
  var last = ""
  if !lines.is_empty() {
    last = lines[lines.len() - 1]
  }
  var status = 255
  if last.starts_with(marker) {
    let rest = last[marker.count_chars()..]
    status = rest.parse_int() ?? 255
  }
  if status != 0 and !lines.is_empty() {
    let message = lines[0..lines.len() - 1].join("\n")
    if message != "" {
      eprint $message
    }
  }
  return RemoteResult(ok: status == 0, stdout: stdout_text)
}

proc remote_cmd(ssh_target: Str, ssh_opts: Str, script: Str, input: Bytes) -> Bool {
  return remote_exec(ssh_target, ssh_opts, script, input).ok
}

proc remote_output(ssh_target: Str, ssh_opts: Str, script: Str) -> Str? {
  let result = remote_exec(ssh_target, ssh_opts, script, b"")
  if !result.ok {
    return null
  }
  return result.stdout
}

proc root_cmd(ssh_target: Str, ssh_opts: Str, elevate: Str, script: Str, input: Bytes) -> Bool {
  return remote_cmd(ssh_target, ssh_opts, f"{elevate} -n sh -c '{single_quote(script)}'", input)
}

proc root_output(ssh_target: Str, ssh_opts: Str, elevate: Str, script: Str) -> Str? {
  return remote_output(ssh_target, ssh_opts, f"{elevate} -n sh -c '{single_quote(script)}'")
}

proc config_present(platform: Str, ssh_target: Str, ssh_opts: Str, elevate: Str, remote_config: Str) -> Bool {
  if platform == "launchd" {
    return remote_cmd(ssh_target, ssh_opts, f"test -f '{remote_config}'", b"")
  }
  return root_cmd(ssh_target, ssh_opts, elevate, f"test -f {remote_config}", b"")
}

proc read_config(platform: Str, ssh_target: Str, ssh_opts: Str, elevate: Str, remote_config: Str) -> Str? {
  if platform == "launchd" {
    return remote_output(ssh_target, ssh_opts, f"cat '{remote_config}'")
  }
  return root_output(ssh_target, ssh_opts, elevate, f"cat {remote_config}")
}

proc token_present(platform: Str, ssh_target: Str, ssh_opts: Str, elevate: Str, remote_token: Str) -> Bool {
  if platform == "launchd" {
    return remote_cmd(ssh_target, ssh_opts, f"test -f '{remote_token}'", b"")
  }
  return root_cmd(ssh_target, ssh_opts, elevate, f"test -f {remote_token}", b"")
}

proc unit_present(platform: Str, ssh_target: Str, ssh_opts: Str, elevate: Str, remote_unit: Str) -> Bool {
  if platform == "launchd" {
    return remote_cmd(ssh_target, ssh_opts, f"test -f '{remote_unit}'", b"")
  }
  return root_cmd(ssh_target, ssh_opts, elevate, f"test -f {remote_unit}", b"")
}

proc read_unit(platform: Str, ssh_target: Str, ssh_opts: Str, elevate: Str, remote_unit: Str) -> Str? {
  if platform == "launchd" {
    return remote_output(ssh_target, ssh_opts, f"cat '{remote_unit}'")
  }
  return root_output(ssh_target, ssh_opts, elevate, f"cat {remote_unit}")
}

proc tail_log(platform: Str, ssh_target: Str, ssh_opts: Str, elevate: Str, remote_log: Str) -> Str? {
  if platform == "launchd" {
    return remote_output(ssh_target, ssh_opts, f"tail -20 '{remote_log}'")
  }
  return root_output(ssh_target, ssh_opts, elevate, f"tail -20 {remote_log}")
}

proc api(call_args: List[Str]) -> ApiResult {
  var argv: List[Str] = ["curl", "-fsS"]
  argv += call_args
  let plan = process.command_argv("curl", argv)
  let result = match process.capture(plan) {
    Ok(value) => value
    Err(_) => { return ApiResult(ok: false, stdout: "") }
  }
  let stderr_text = result.stderr.utf8() ?? ""
  if stderr_text != "" {
    eprint stderr_text.trim()
  }
  return ApiResult(ok: result.status.ok, stdout: result.stdout.utf8() ?? "")
}

proc api_receipt(base: Str, host_id: Str) -> Result[Int, Error] {
  let response = api([base + "/api/v1/hosts"])
  if !response.ok {
    fail "hosts request failed"
  }
  let doc = decode_map(response.stdout)?
  let entries = hosts_of(doc)?
  for entry in entries {
    let id = str_field(entry, "hostId") ?? ""
    if id == host_id {
      return Ok(int_field(entry, "lastReceivedAtMs") ?? 0)
    }
  }
  return Ok(0)
}

proc server_name(doc: Map[Any], host_id: Str) -> Result[Str, Error] {
  let entries = hosts_of(doc)?
  for entry in entries {
    if (str_field(entry, "hostId") ?? "") == host_id {
      return Ok(str_field(entry, "name") ?? "")
    }
  }
  return Ok("")
}

proc register_profile(response: Map[Any], profile: Str, base: Str, host_id: Str, name: Str) -> Map[Any] {
  var collection: Map[Any] = {}
  var matched = false
  match map_field(response, "collection") {
    Ok(collection_map) => {
      collection = collection_map
      matched = (str_field(collection_map, "profile") ?? "") == profile
    }
    Err(_) => {}
  }
  if !matched {
    die(name, f"{base} did not register the '{profile}' profile for {host_id}; it runs a release without collection profiles")
  }
  return collection
}

proc install_remote(ssh_target: Str, ssh_opts: Str, name: Str, path: Str, mode: Str, source: Path, input: Bytes) {
  let script = f"cat > '{path}.new' && chmod '{mode}' '{path}.new' && mv -f '{path}.new' '{path}'"
  if !remote_cmd(ssh_target, ssh_opts, script, input) {
    die(name, f"cannot install {path}")
  }
}

proc install_root(ssh_target: Str, ssh_opts: Str, elevate: Str, name: Str, path: Str, mode: Str, owner: Str, source: Path, input: Bytes) {
  let script = f"cat > {path}.new && chmod {mode} {path}.new && chown {owner} {path}.new && mv -f {path}.new {path}"
  if !root_cmd(ssh_target, ssh_opts, elevate, script, input) {
    die(name, f"cannot install {path}")
  }
}

proc print_tail(text: Str?) {
  if let value = text {
    if value != "" {
      eprint value.trim()
    }
  }
}

proc extract_token(response: Map[Any]) -> Str {
  if "token" in response {
    match response.get("token") {
      Ok(value) => match value.require(Str) {
        Ok(text) => return text
        Err(_) => {}
      }
      Err(_) => {}
    }
  }
  return ""
}

let name = if args.len() >= 1 { args[0] } else { "" }
let ssh_target = if args.len() >= 2 { args[1] } else { "" }
let profile = if args.len() >= 3 { args[2] } else { "" }
if name == "" or ssh_target == "" {
  eprint "usage: deploy/add-host.xsh <name> <user@host|local> [collection profile]"
  exit 2
}

let script = module.path() ?? process.script_path()?
let repo = script.parent().parent().resolve()?
let base_raw = env.get_or("STATS_URL", "")?
let base = if base_raw == "" { "https://stats.17166969.xyz" } else { base_raw }
let label = "xyz.17166969.stats"

var manifest_doc: Map[Any] = {}
match read_map(repo / "deploy/hosts.json") {
  Ok(value) => {
    manifest_doc = value
  }
  Err(_) => {}
}
if "hosts" in manifest_doc {
  match map_field(manifest_doc, "hosts") {
    Ok(hosts_map) => {
      if name in hosts_map {
        die(name, f"this host is deployed by iac; run xsh tasks.xsh -- deploy-host --key {name}")
      }
    }
    Err(_) => {}
  }
}

let scratch_parent = repo / ".work/tmp"
scratch_parent.mkdir()?
e"STATS_SCRATCH_PARENT" = scratch_parent.resolve()?.display()
let work_parent = fs.open_root(scratch_parent)?

with work_root = work_parent.tempdir(prefix: "add-host.")? {
  let work = work_root.host_path()?
  e"STATS_SCRATCH_DIR" = work.display()

  let opts_raw = env.get_or("SSH_OPTS", "")?
  let ssh_opts = if opts_raw == "" { "-o BatchMode=yes -o ConnectTimeout=10" } else { opts_raw }

  let remote_os_raw = remote_output(ssh_target, ssh_opts, "uname -s")
  if remote_os_raw == null {
    die(name, f"cannot reach {ssh_target} over SSH")
  }
  let remote_os = (remote_os_raw ?? "").trim()
  let remote_arch_raw = remote_output(ssh_target, ssh_opts, "uname -m")
  if remote_arch_raw == null {
    die(name, f"cannot read the architecture on {ssh_target}")
  }
  let remote_arch = (remote_arch_raw ?? "").trim()

  let plist_source = repo / "agent/contrib/launchd/xyz.17166969.stats.plist"
  let openrc_source = repo / "agent/contrib/openrc/stats"
  var platform = ""
  var elevate = ""
  var home = ""
  var artifact = repo / "agent/target/release/stats"
  var build_hint = "xsh tasks.xsh -- agent-build"
  var remote_bin = ""
  var remote_dir = ""
  var remote_config = ""
  var remote_token = ""
  var remote_unit = ""
  var remote_log = ""

  if remote_os == "Darwin" {
    platform = "launchd"
    let local_os_output = run.capture --text uname -s
    let local_os = if local_os_output.status.ok { local_os_output.stdout.trim() } else { "" }
    if local_os != "Darwin" {
      die(name, "installing a macOS agent needs a Mac to build the native binary")
    }
    let local_arch_output = run.capture --text uname -m
    let local_arch = if local_arch_output.status.ok { local_arch_output.stdout.trim() } else { "" }
    if remote_arch != local_arch {
      die(name, f"{ssh_target} runs {remote_arch} but this machine builds {local_arch}; build and run on a matching Mac")
    }
    let home_raw = remote_output(ssh_target, ssh_opts, "printf %s \"$HOME\"")
    if home_raw == null {
      die(name, f"cannot read the home directory on {ssh_target}")
    }
    home = (home_raw ?? "").trim()
    if !home.starts_with("/") {
      die(name, f"the home directory on {ssh_target} is not absolute")
    }
    if "|" in home {
      die(name, f"the home directory on {ssh_target} contains a pipe")
    }
    if !remote_cmd(ssh_target, ssh_opts, "command -v launchctl >/dev/null 2>&1", b"") {
      die(name, f"{ssh_target} has no launchctl")
    }
    let plist_kind = match plist_source.kind(follow_symlinks: true) {
      Ok(kind) => kind ?? ""
      Err(_) => ""
    }
    if plist_kind != "file" {
      die(name, f"missing {plist_source.display()}")
    }
    artifact = repo / "agent/target/release/stats"
    build_hint = "xsh tasks.xsh -- agent-build-macos"
    let artifact_kind = match artifact.kind(follow_symlinks: true) {
      Ok(kind) => kind ?? ""
      Err(_) => ""
    }
    if artifact_kind != "file" {
      die(name, f"missing {artifact.display()}; run {build_hint}")
    }
    remote_bin = f"{home}/.local/bin/stats"
    remote_dir = f"{home}/.config/stats"
    remote_config = f"{remote_dir}/agent.json"
    remote_token = f"{remote_dir}/token"
    remote_unit = f"{home}/Library/LaunchAgents/{label}.plist"
    remote_log = f"{home}/Library/Logs/stats.log"
  } else if remote_os == "Linux" {
    platform = "openrc"
    if !remote_cmd(ssh_target, ssh_opts, "test -x /sbin/rc-service && test -x /sbin/rc-update", b"") {
      die(name, f"{ssh_target} does not run OpenRC; add-host supports Alpine hosts")
    }
    let openrc_kind = match openrc_source.kind(follow_symlinks: true) {
      Ok(kind) => kind ?? ""
      Err(_) => ""
    }
    if openrc_kind != "file" {
      die(name, f"missing {openrc_source.display()}")
    }
    var rust_target = ""
    if remote_arch == "x86_64" or remote_arch == "amd64" {
      rust_target = "x86_64-unknown-linux-musl"
    } else if remote_arch == "aarch64" or remote_arch == "arm64" {
      rust_target = "aarch64-unknown-linux-musl"
    } else {
      die(name, f"{ssh_target} runs {remote_arch}, which has no static agent target")
    }
    let cargo_text = match (repo / "agent/Cargo.toml").read_text() {
      Ok(text) => text
      Err(_) => ""
    }
    let version_pattern = regex.compile("^version = \"([^\"]*)\"")?
    var version = ""
    for line in cargo_text.lines() {
      let captures = version_pattern.captures(line)
      if captures.len() > 1 {
        version = captures[1]
        break
      }
    }
    if version == "" {
      die(name, "cannot read the agent version")
    }
    artifact = repo / "agent/dist" / f"stats-{version}-{rust_target}"
    build_hint = "xsh tasks.xsh -- agent-build"
    let artifact_kind = match artifact.kind(follow_symlinks: true) {
      Ok(kind) => kind ?? ""
      Err(_) => ""
    }
    if artifact_kind != "file" {
      die(name, f"missing {artifact.display()}; run {build_hint}")
    }
    remote_bin = "/usr/local/bin/stats"
    remote_dir = "/etc/stats"
    remote_config = f"{remote_dir}/agent.json"
    remote_token = f"{remote_dir}/token"
    remote_unit = "/etc/init.d/stats"
    remote_log = "/var/log/stats.log"
    let configured_elevate = env.get_or("ELEVATE", "")?
    elevate = configured_elevate
    if elevate == "" {
      if remote_cmd(ssh_target, ssh_opts, "command -v doas >/dev/null 2>&1", b"") {
        elevate = "doas"
      } else if remote_cmd(ssh_target, ssh_opts, "command -v sudo >/dev/null 2>&1", b"") {
        elevate = "sudo"
      } else {
        die(name, f"{ssh_target} has neither doas nor sudo")
      }
    }
    if elevate != "doas" and elevate != "sudo" {
      die(name, f"unsupported ELEVATE '{elevate}'")
    }
    if !remote_cmd(ssh_target, ssh_opts, f"{elevate} -n true", b"") {
      die(name, f"{elevate} -n failed on {ssh_target}; passwordless elevation is required")
    }
  } else {
    die(name, f"{ssh_target} runs {remote_os}; add-host supports macOS and Alpine/OpenRC Linux")
  }

  let hosts_response = api([base + "/api/v1/hosts"])
  if !hosts_response.ok {
    die(name, f"cannot read {base}/api/v1/hosts; run it from a tailnet device")
  }
  var hosts_doc: Map[Any] = {}
  match decode_map(hosts_response.stdout) {
    Ok(value) => {
      hosts_doc = value
    }
    Err(_) => {}
  }

  var remote_agent: Map[Any] = {}
  var remote_host_id = ""
  if config_present(platform, ssh_target, ssh_opts, elevate, remote_config) {
    let remote_agent_text = read_config(platform, ssh_target, ssh_opts, elevate, remote_config)
    if remote_agent_text == null {
      die(name, f"cannot read {remote_config}")
    }
    match decode_map(remote_agent_text ?? "") {
      Ok(value) => {
        remote_agent = value
        let host_id_value = str_field(value, "hostId")
        if host_id_value == null {
          die(name, f"{remote_config} has no hostId")
        }
        remote_host_id = host_id_value ?? ""
      }
      Err(_) => {
        die(name, f"{remote_config} has no hostId")
      }
    }
  }

  var host_id = ""
  var token_needed = false
  var token_text = ""
  var token_response: Map[Any] = {}
  var collection: Map[Any] = {}

  if remote_host_id != "" {
    host_id = remote_host_id
    let found_name = match server_name(hosts_doc, host_id) {
      Ok(value) => value
      Err(_) => {
        die(name, "cannot read the host list")
        ""
      }
    }
    if found_name == "" {
      die(name, f"the config at {remote_config} uses hostId {host_id}, which {base} does not know or has retired; move that file aside and rerun to register this machine anew")
    }
    if found_name != name {
      die(name, f"{ssh_target} is configured as '{found_name}', not '{name}'")
    }
    if !token_present(platform, ssh_target, ssh_opts, elevate, remote_token) {
      print f"{name}: token file is missing; rotating the token for {host_id}"
      let rotate = api(["-X", "POST", f"{base}/api/v1/admin/hosts/{host_id}/rotate"])
      if !rotate.ok {
        die(name, f"cannot rotate the token for {host_id}")
      }
      match decode_map(rotate.stdout) {
        Ok(value) => {
          token_response = value
          token_text = extract_token(value)
        }
        Err(_) => {
          die(name, f"cannot rotate the token for {host_id}")
        }
      }
      token_needed = true
    }
  } else {
    let entries = match hosts_of(hosts_doc) {
      Ok(value) => value
      Err(_) => {
        die(name, "cannot read the host list")
        []
      }
    }
    var count = 0
    var listed: Map[Any] = {}
    for entry in entries {
      if (str_field(entry, "name") ?? "") == name {
        count += 1
        listed = entry
      }
    }
    if count == 0 {
      let body = if profile == "" {
        json.encode({name: name}, field_order: ["name"])?
      } else {
        json.encode({name: name, collection: {profile: profile}}, field_order: ["name", "collection"])?
      }
      let create = api(["-X", "POST", "-H", "content-type: application/json", "--data", body, base + "/api/v1/admin/hosts"])
      if !create.ok {
        die(name, "cannot create the host")
      }
      var created: Map[Any] = {}
      match decode_map(create.stdout) {
        Ok(value) => {
          created = value
          token_response = value
        }
        Err(_) => {
          die(name, "the create response has no hostId")
        }
      }
      let created_id = str_field(created, "hostId")
      if created_id == null or (created_id ?? "") == "" {
        die(name, "the create response has no hostId")
      }
      host_id = created_id ?? ""
      token_text = extract_token(created)
      token_needed = true
      print f"{name}: created host {host_id}"
    } else if count == 1 {
      let existing_id = str_field(listed, "hostId")
      if existing_id == null {
        die(name, "cannot read the host list")
      }
      host_id = existing_id ?? ""
      var registered_profile = ""
      match map_field(listed, "collection") {
        Ok(existing_collection) => {
          registered_profile = str_field(existing_collection, "profile") ?? ""
        }
        Err(_) => {}
      }
      if profile == "ephemeral" or registered_profile == "ephemeral" {
        die(name, f"{host_id} has this name and this machine has no config of it, so it is another machine; run statsctl host retire --host {host_id} --reason REASON, then rerun to register this one")
      }
      print f"{name}: no local config; rotating the token for existing host {host_id}"
      let rotate = api(["-X", "POST", f"{base}/api/v1/admin/hosts/{host_id}/rotate"])
      if !rotate.ok {
        die(name, f"cannot rotate the token for {host_id}")
      }
      match decode_map(rotate.stdout) {
        Ok(value) => {
          token_response = value
          token_text = extract_token(value)
        }
        Err(_) => {
          die(name, f"cannot rotate the token for {host_id}")
        }
      }
      token_needed = true
    } else {
      die(name, f"{base} has {count} hosts named '{name}'; purge the extras or choose another name")
    }
  }

  (work / "token").write(token_text, mode: 0o600)?

  var host_in_list = false
  var listed_collection: Map[Any] = {}
  var listed_profile = ""
  match hosts_of(hosts_doc) {
    Ok(entries) => {
      for entry in entries {
        if (str_field(entry, "hostId") ?? "") == host_id {
          host_in_list = true
          match map_field(entry, "collection") {
            Ok(collection_map) => {
              listed_collection = collection_map
              listed_profile = str_field(collection_map, "profile") ?? ""
            }
            Err(_) => {}
          }
          break
        }
      }
    }
    Err(_) => {}
  }
  if profile != "" and host_in_list {
    if listed_profile != profile {
      let body = json.encode({collection: {profile: profile}}, field_order: ["collection"])?
      let patch = api(["-X", "PATCH", "-H", "content-type: application/json", "--data", body, f"{base}/api/v1/admin/hosts/{host_id}"])
      if !patch.ok {
        die(name, f"cannot register the '{profile}' profile for {host_id}")
      }
      match decode_map(patch.stdout) {
        Ok(value) => {
          collection = register_profile(value, profile, base, host_id, name)
        }
        Err(_) => {
          die(name, f"{base} did not register the '{profile}' profile for {host_id}; it runs a release without collection profiles")
        }
      }
    } else {
      collection = listed_collection
    }
  } else if profile != "" {
    collection = register_profile(token_response, profile, base, host_id, name)
  } else {
    collection = listed_collection
  }

  let upload_ms = int_field(collection, "uploadIntervalMs") ?? 30000

  var agent_map: Map[Any] = {}
  if remote_host_id != "" {
    for {key, value} in remote_agent {
      agent_map[key] = value
    }
  }
  agent_map["endpoint"] = base
  agent_map["hostId"] = host_id
  agent_map["tokenFile"] = remote_token
  for {key, value} in collection {
    if key != "profile" {
      agent_map[key] = value
    }
  }
  (work / "agent.json").write(json.encode(agent_map, pretty: true)? + "\n")?

  if platform == "launchd" {
    let plist_text = match plist_source.read_text() {
      Ok(text) => text
      Err(_) => ""
    }
    (work / "unit").write(plist_text.replace("HOME_DIR", with: home))?
  } else {
    let source_bytes = match openrc_source.read_bytes() {
      Ok(data) => data
      Err(_) => b""
    }
    (work / "unit").write(source_bytes)?
  }

  let local_hash = match hash.sha256(artifact) {
    Ok(digest) => digest.hex()
    Err(_) => {
      die(name, f"cannot read {artifact.display()}")
      ""
    }
  }
  let remote_hash_raw = remote_output(ssh_target, ssh_opts, f"if [ -f '{remote_bin}' ]; then sha256sum '{remote_bin}' | cut -d' ' -f1; fi")
  if remote_hash_raw == null {
    die(name, f"cannot read {remote_bin}")
  }
  let remote_hash = (remote_hash_raw ?? "").trim()
  let binary_changed = local_hash != remote_hash

  var config_changed = true
  if config_present(platform, ssh_target, ssh_opts, elevate, remote_config) {
    let remote_config_text = read_config(platform, ssh_target, ssh_opts, elevate, remote_config)
    if remote_config_text == null {
      die(name, f"cannot read {remote_config}")
    }
    let agent_text = match (work / "agent.json").read_text() {
      Ok(text) => text
      Err(_) => ""
    }
    match decode_map(remote_config_text ?? "") {
      Ok(remote_map) => match decode_map(agent_text) {
        Ok(agent_map_compare) => {
          config_changed = json.encode(remote_map)? != json.encode(agent_map_compare)?
        }
        Err(_) => {}
      }
      Err(_) => {}
    }
  }

  var unit_changed = true
  if unit_present(platform, ssh_target, ssh_opts, elevate, remote_unit) {
    let remote_unit_text = read_unit(platform, ssh_target, ssh_opts, elevate, remote_unit)
    if remote_unit_text == null {
      die(name, f"cannot read {remote_unit}")
    }
    let local_unit_text = match (work / "unit").read_text() {
      Ok(text) => text
      Err(_) => ""
    }
    if (remote_unit_text ?? "") == local_unit_text {
      unit_changed = false
    }
  }

  let token_bytes = match (work / "token").read_bytes() {
    Ok(data) => data
    Err(_) => b""
  }
  let agent_bytes = match (work / "agent.json").read_bytes() {
    Ok(data) => data
    Err(_) => b""
  }
  let unit_bytes = match (work / "unit").read_bytes() {
    Ok(data) => data
    Err(_) => b""
  }

  if platform == "launchd" {
    if !remote_cmd(ssh_target, ssh_opts, f"mkdir -p '{home}/.local/bin' '{remote_dir}' '{home}/Library/LaunchAgents' '{home}/Library/Logs' && chmod 700 '{remote_dir}'", b"") {
      die(name, "cannot create the install directories")
    }
    if binary_changed {
      let artifact_bytes = match artifact.read_bytes() {
        Ok(data) => data
        Err(_) => {
          die(name, f"cannot install {remote_bin}")
          b""
        }
      }
      install_remote(ssh_target, ssh_opts, name, remote_bin, "0755", artifact, artifact_bytes)
    }
    if token_needed {
      install_remote(ssh_target, ssh_opts, name, remote_token, "0600", work / "token", token_bytes)
    }
    if config_changed {
      install_remote(ssh_target, ssh_opts, name, remote_config, "0600", work / "agent.json", agent_bytes)
    }
    if unit_changed {
      install_remote(ssh_target, ssh_opts, name, remote_unit, "0644", work / "unit", unit_bytes)
    }

    let uid_raw = remote_output(ssh_target, ssh_opts, "id -u")
    if uid_raw == null {
      die(name, f"cannot read the uid on {ssh_target}")
    }
    let uid = (uid_raw ?? "").trim()
    let service = f"gui/{uid}/{label}"
    var loaded = false
    if remote_cmd(ssh_target, ssh_opts, f"launchctl print '{service}' >/dev/null 2>&1", b"") {
      loaded = true
    }
    if binary_changed or token_needed or config_changed or unit_changed or !loaded {
      if !remote_cmd(ssh_target, ssh_opts, f"launchctl bootout '{service}' >/dev/null 2>&1 || true", b"") {
        die(name, f"cannot stop {label}")
      }
      var started = false
      for _ in range(5) {
        if remote_cmd(ssh_target, ssh_opts, f"launchctl bootstrap 'gui/{uid}' '{remote_unit}'", b"") {
          started = true
          break
        }
        let sleep_status = run.status sleep 2
        if !sleep_status.ok {
          exit exit_code(sleep_status)
        }
      }
      if !started {
        print_tail(tail_log(platform, ssh_target, ssh_opts, elevate, remote_log))
        die(name, f"launchd did not load {label}")
      }
      print f"{name}: agent started"
    } else {
      print f"{name}: agent already current"
    }
    if !remote_cmd(ssh_target, ssh_opts, f"launchctl print '{service}' >/dev/null 2>&1", b"") {
      print_tail(tail_log(platform, ssh_target, ssh_opts, elevate, remote_log))
      die(name, f"launchd did not load {label}")
    }
  } else {
    if !root_cmd(ssh_target, ssh_opts, elevate, "id stats >/dev/null 2>&1", b"") {
      var adduser = ""
      for candidate in ["/usr/sbin/adduser", "/sbin/adduser"] {
        if remote_cmd(ssh_target, ssh_opts, f"test -x {candidate}", b"") {
          adduser = candidate
          break
        }
      }
      if adduser == "" {
        die(name, f"{ssh_target} has no adduser; create the stats group and user, then rerun")
      }
      var nologin = "/sbin/nologin"
      if !remote_cmd(ssh_target, ssh_opts, "test -x /sbin/nologin", b"") {
        nologin = "/usr/sbin/nologin"
      }
      if !root_cmd(ssh_target, ssh_opts, elevate, "getent group stats >/dev/null 2>&1", b"") {
        var addgroup = ""
        for candidate in ["/usr/sbin/addgroup", "/sbin/addgroup"] {
          if remote_cmd(ssh_target, ssh_opts, f"test -x {candidate}", b"") {
            addgroup = candidate
            break
          }
        }
        if addgroup == "" {
          die(name, f"{ssh_target} has no addgroup; create the stats group, then rerun")
        }
        if !root_cmd(ssh_target, ssh_opts, elevate, f"{addgroup} -S stats", b"") {
          die(name, "cannot create the stats group")
        }
      }
      if !root_cmd(ssh_target, ssh_opts, elevate, f"{adduser} -S -D -H -G stats -s {nologin} stats", b"") {
        die(name, "cannot create the stats user")
      }
    }

    if !root_cmd(ssh_target, ssh_opts, elevate, f"mkdir -p {remote_dir} && chmod 0700 {remote_dir} && chown stats:stats {remote_dir}", b"") {
      die(name, f"cannot create {remote_dir}")
    }
    if !root_cmd(ssh_target, ssh_opts, elevate, f"mkdir -p /usr/local/bin && touch {remote_log} && chown stats:stats {remote_log} && chmod 0640 {remote_log}", b"") {
      die(name, f"cannot prepare {remote_log}")
    }
    if binary_changed {
      if remote_cmd(ssh_target, ssh_opts, f"test -f {remote_bin}", b"") {
        if !root_cmd(ssh_target, ssh_opts, elevate, f"cp -p {remote_bin} {remote_bin}.prev", b"") {
          die(name, f"cannot save {remote_bin}.prev")
        }
      }
      let artifact_bytes = match artifact.read_bytes() {
        Ok(data) => data
        Err(_) => {
          die(name, f"cannot install {remote_bin}")
          b""
        }
      }
      install_root(ssh_target, ssh_opts, elevate, name, remote_bin, "0755", "0:0", artifact, artifact_bytes)
    }
    if token_needed {
      install_root(ssh_target, ssh_opts, elevate, name, remote_token, "0600", "stats:stats", work / "token", token_bytes)
    }
    if config_changed {
      install_root(ssh_target, ssh_opts, elevate, name, remote_config, "0600", "stats:stats", work / "agent.json", agent_bytes)
    }
    if unit_changed {
      install_root(ssh_target, ssh_opts, elevate, name, remote_unit, "0755", "0:0", work / "unit", unit_bytes)
    }

    var active = false
    if root_cmd(ssh_target, ssh_opts, elevate, "/sbin/rc-service stats status >/dev/null 2>&1", b"") {
      active = true
    }
    if binary_changed or token_needed or config_changed or unit_changed or !active {
      if !root_cmd(ssh_target, ssh_opts, elevate, "/sbin/rc-update add stats default >/dev/null", b"") {
        die(name, "cannot enable the stats service")
      }
      if active {
        if !root_cmd(ssh_target, ssh_opts, elevate, "rm -f /run/stats.pid && /sbin/rc-service stats restart >/dev/null", b"") {
          die(name, "cannot restart the stats service")
        }
      } else {
        if !root_cmd(ssh_target, ssh_opts, elevate, "rm -f /run/stats.pid && /sbin/rc-service stats start >/dev/null", b"") {
          die(name, "cannot start the stats service")
        }
      }
      print f"{name}: agent started"
    } else {
      print f"{name}: agent already current"
    }
    if !root_cmd(ssh_target, ssh_opts, elevate, "/sbin/rc-service stats status >/dev/null 2>&1", b"") {
      print_tail(tail_log(platform, ssh_target, ssh_opts, elevate, remote_log))
      die(name, "the stats service is not active")
    }
  }

  let baseline = match api_receipt(base, host_id) {
    Ok(value) => value
    Err(_) => {
      die(name, f"cannot read the receipt for {host_id}")
      0
    }
  }
  let wait_seconds = upload_ms / 1000 + 60
  let start_output = run.capture --text date +%s
  let start = if start_output.status.ok { (start_output.stdout.trim()).parse_int() ?? 0 } else { 0 }
  let deadline = start + wait_seconds
  while true {
    var current = 0
    match api_receipt(base, host_id) {
      Ok(value) => {
        current = value
      }
      Err(_) => {
        current = 0
      }
    }
    if current > baseline {
      print f"{name}: reporting as {host_id}"
      exit 0
    }
    let now_output = run.capture --text date +%s
    let now = if now_output.status.ok { (now_output.stdout.trim()).parse_int() ?? 0 } else { 0 }
    if now >= deadline {
      print_tail(tail_log(platform, ssh_target, ssh_opts, elevate, remote_log))
      die(name, f"no upload within {wait_seconds}s")
    }
    let sleep_status = run.status sleep 5
    if !sleep_status.ok {
      exit exit_code(sleep_status)
    }
  }
}
