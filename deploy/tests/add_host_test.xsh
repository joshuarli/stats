use helper as h

const SETTINGS_JSON = "{\"sampleIntervalMs\":60000,\"uploadIntervalMs\":300000,\"requestTimeoutMs\":10000,\"maxQueueSamples\":120,\"families\":[\"cpu\",\"load\"]}"
const ECONOMICAL_JSON = "{\"profile\":\"economical\",\"sampleIntervalMs\":60000,\"uploadIntervalMs\":300000,\"requestTimeoutMs\":10000,\"maxQueueSamples\":120,\"families\":[\"cpu\",\"load\"]}"

type Workspace = {tree: Path, bin: Path, state: Path}
type AddHostOutcome = {code: Int, stderr: Str, stdout: Str, installed: Map[Any]?, requests: List[Str]}

proc make_workspace(ctx, name: Str) -> Workspace {
  let directory = test.temp_dir(ctx, name: name)?
  let tree = directory / "tree"
  let bin = directory / "bin"
  let state = directory / "state"
  for path in [tree / "deploy", tree / "agent/dist", tree / "agent/target/release", tree / "agent/contrib/openrc", tree / "agent/contrib/launchd", tree / ".work/tmp", bin, state] {
    path.mkdir()?
  }
  h.copy_file(p"deploy/hosts.json", tree / "deploy/hosts.json")
  h.copy_file(p"deploy/add-host.xsh", tree / "deploy/add-host.xsh")
  h.copy_file(p"agent/contrib/openrc/stats", tree / "agent/contrib/openrc/stats")
  h.copy_file(p"agent/contrib/launchd/xyz.17166969.stats.plist", tree / "agent/contrib/launchd/xyz.17166969.stats.plist")
  (tree / "agent/Cargo.toml").write("version = \"9.9.9\"\n")?
  (tree / "agent/dist/stats-9.9.9-aarch64-unknown-linux-musl").write("binary")?
  (tree / "agent/dist/stats-9.9.9-x86_64-unknown-linux-musl").write("binary")?
  (tree / "agent/target/release/stats").write("binary")?
  return Workspace(tree: tree, bin: bin, state: state)
}

proc parse_requests(path: Path) -> List[Str] {
  let lines = match path.read_lines() {
    Ok(value) => value
    Err(_) => []
  }
  var requests: List[Str] = []
  for line in lines {
    if "POST" in line or "PATCH" in line {
      let method = if "PATCH" in line { "PATCH" } else { "POST" }
      if "--data " in line {
        let after = line.split("--data ")[1]
        let body = after.split(" https:")[0]
        requests += [method + " " + body]
      } else {
        requests += [line]
      }
    }
  }
  return requests
}

proc installed_of(state: Path) -> Map[Any]? {
  let path = state / "installed.json"
  match path.exists() {
    Ok(exists) => if exists { return match path.read_text() { Ok(text) => json.decode(text)?.require(Map[Any])?, Err(_) => null } } else { return null }
    Err(_) => return null
  }
}

test reprovisioning_preserves_optional_settings { |ctx|
  # Installing a macOS agent needs a Mac to build it.
  let on_mac = (run.text uname -s).trim() == "Darwin"
  for os_name in if on_mac { ["Darwin", "Linux"] } else { ["Linux"] } {
    let ws = make_workspace(ctx, f"add-host-reprovision-{os_name}")
    let existing = "{\"endpoint\":\"https://old.example.com\",\"hostId\":\"h1\",\"tokenFile\":\"/old/token\",\"services\":[{\"name\":\"web\",\"unit\":\"web.service\"}],\"includeVirtualFilesystems\":true,\"sampleIntervalMs\":1000,\"includeVirtualInterfaces\":true}"
    (ws.state / "existing.json").write(existing)?
    let stub = r"""#!/bin/sh
for arg; do command=$arg; done
marker=$(printf '%s\n' "$command" | sed -n 's/.*\(__STATS_STATUS_[0-9]*__\).*/\1/p')
output=""
status=0
case "$command" in
  *"uname -s"*) output="OS_NAME" ;;
  *"uname -m"*) output="arm64" ;;
  *"printf %s"*) output="/home/owner" ;;
  *"agent.json.new"*) cat > "$STUB_STATE/installed.json" ;;
  *"cat "*"agent.json"*) cat "$STUB_STATE/existing.json" ;;
  *"cat >"*) cat > /dev/null ;;
  *"id -u"*) output="1000" ;;
esac
[ -z "$output" ] || printf '%s\n' "$output"
printf '\n%s%s\n' "$marker" "$status" >&2
"""
    h.install_stub(ws.bin, "ssh", stub.replace("OS_NAME", with: os_name))
    h.install_stub(ws.bin, "curl", r"""n=$(cat "$STUB_STATE/receipts" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$STUB_STATE/receipts"
printf '{"hosts":[{"hostId":"h1","name":"lab","lastReceivedAtMs":%s}]}\n' "$n"
""")
    let env: Record = { PATH: h.tool_path(ws.bin), STUB_STATE: ws.state.display(), STATS_URL: "" }
    let result = h.run_script(ctx.xsh_bin, ws.tree / "deploy/add-host.xsh", ["lab", "root@lab"], env, p".", b"")?
    assert result.code == 0, result.stderr
    let installed = installed_of(ws.state) ?? {}
    let token_file = if os_name == "Linux" { "/etc/stats/token" } else { "/home/owner/.config/stats/token" }
    var expected = json.decode(existing)?.require(Map[Any])?
    expected["endpoint"] = "https://stats.17166969.xyz"
    expected["tokenFile"] = token_file
    assert json.encode(installed)? == json.encode(expected)?
    let leftovers: List[Str] = collect { for entry in fs.children(ws.tree / ".work/tmp")? { yield entry.name } }
    assert leftovers.is_empty()
  }
}

proc provision_case(ctx, name: Str, existing: Bool, listed: Bool, known: Str, registered: Str, args: List[Str]) -> AddHostOutcome {
  let ws = make_workspace(ctx, f"add-host-{name}")
  (ws.state / "existing.json").write("{\"endpoint\":\"https://old.example.com\",\"hostId\":\"h1\",\"tokenFile\":\"/etc/stats/token\",\"sampleIntervalMs\":15000,\"includeVirtualInterfaces\":true}")?
  let registered_json = if registered == "" {
    "{\"hostId\":\"h1\",\"token\":\"synthetic-token\"}"
  } else {
    "{\"hostId\":\"h1\",\"token\":\"synthetic-token\",\"collection\":" + registered + "}"
  }
  (ws.state / "registered.json").write(registered_json)?
  let existing_flag = if existing { "true" } else { "false" }
  let ssh_stub = r"""#!/bin/sh
for arg; do command=$arg; done
marker=$(printf '%s\n' "$command" | sed -n 's/.*\(__STATS_STATUS_[0-9]*__\).*/\1/p')
output=""
status=0
case "$command" in
  *"uname -s"*) output="Linux" ;;
  *"uname -m"*) output="x86_64" ;;
  *"agent.json.new"*) cat > "$STUB_STATE/installed.json" ;;
  *"agent.json"*)
    if [ EXISTING_FLAG = true ]; then
      case "$command" in *"cat "*) cat "$STUB_STATE/existing.json" ;; esac
    else
      status=1
    fi ;;
  *"cat >"*) cat > /dev/null ;;
esac
[ -z "$output" ] || printf '%s\n' "$output"
printf '\n%s%s\n' "$marker" "$status" >&2
"""
  h.install_stub(ws.bin, "ssh", ssh_stub.replace("EXISTING_FLAG", with: existing_flag))
  let listed_flag = if listed or existing { "true" } else { "false" }
  let host_template = if known == "" {
    "{\"hostId\":\"h1\",\"name\":\"lab\",\"lastReceivedAtMs\":__N__}"
  } else {
    "{\"hostId\":\"h1\",\"name\":\"lab\",\"collection\":" + known + ",\"lastReceivedAtMs\":__N__}"
  }
  let curl_stub = r"""case "$*" in
  *POST*|*PATCH*) printf '%s\n' "$*" >> "$STUB_STATE/requests"; cat "$STUB_STATE/registered.json"; exit 0 ;;
esac
n=$(cat "$STUB_STATE/receipts" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$STUB_STATE/receipts"
if [ "$n" = 1 ] && [ LISTED_FLAG = false ]; then echo '{"hosts":[]}'; exit 0; fi
host=$(printf '%s' 'HOST_TEMPLATE' | sed "s/__N__/$n/")
printf '{"hosts":[%s]}\n' "$host"
"""
  let curl_body = curl_stub.replace("LISTED_FLAG", with: listed_flag).replace("HOST_TEMPLATE", with: host_template)
  h.install_stub(ws.bin, "curl", curl_body)
  let env: Record = { PATH: h.tool_path(ws.bin), STUB_STATE: ws.state.display(), STATS_URL: "" }
  let result = h.run_script(ctx.xsh_bin, ws.tree / "deploy/add-host.xsh", args, env, p".", b"")?
  return AddHostOutcome(code: result.code, stderr: result.stderr, stdout: result.stdout, installed: installed_of(ws.state), requests: parse_requests(ws.state / "requests"))
}

test add_host_registers_profile_and_installs_resolved_settings { |ctx|
  let changed = provision_case(ctx, "changed", true, true, "", ECONOMICAL_JSON, ["lab", "root@lab", "economical"])
  assert changed.code == 0, changed.stderr
  assert changed.requests == ["PATCH {\"collection\":{\"profile\":\"economical\"}}"]
  let settings = json.decode(SETTINGS_JSON)?.require(Map[Any])?
  var changed_expected: Map[Any] = {endpoint: "https://stats.17166969.xyz", hostId: "h1", tokenFile: "/etc/stats/token", includeVirtualInterfaces: true}
  for {key, value} in settings { changed_expected[key] = value }
  assert json.encode(changed.installed ?? {})? == json.encode(changed_expected)?

  let kept = provision_case(ctx, "kept", true, true, ECONOMICAL_JSON, "", ["lab", "root@lab"])
  assert kept.code == 0, kept.stderr
  assert kept.requests.is_empty()
  let kept_installed = kept.installed ?? {}
  assert kept_installed.get("uploadIntervalMs")?.require(Int)? == 300000

  let created = provision_case(ctx, "created", false, false, ECONOMICAL_JSON, ECONOMICAL_JSON, ["lab", "root@lab", "economical"])
  assert created.code == 0, created.stderr
  assert created.requests == ["POST {\"name\":\"lab\",\"collection\":{\"profile\":\"economical\"}}"]
  var created_expected: Map[Any] = {endpoint: "https://stats.17166969.xyz", hostId: "h1", tokenFile: "/etc/stats/token"}
  for {key, value} in settings { created_expected[key] = value }
  assert json.encode(created.installed ?? {})? == json.encode(created_expected)?

  let older = provision_case(ctx, "older", false, false, "", "", ["lab", "root@lab", "economical"])
  assert older.code == 1
  assert rx"did not register the 'economical' profile".matches(older.stderr)
  assert older.installed == null

  let ephemeral_json = "{\"profile\":\"ephemeral\",\"sampleIntervalMs\":60000,\"uploadIntervalMs\":300000,\"requestTimeoutMs\":10000,\"maxQueueSamples\":120,\"families\":[\"cpu\",\"load\"]}"
  let replace_known = provision_case(ctx, "ephemeral-known", false, true, ephemeral_json, ephemeral_json, ["lab", "root@lab"])
  assert replace_known.code == 1
  assert rx"host retire --host h1".matches(replace_known.stderr)
  assert replace_known.requests.is_empty() and replace_known.installed == null
  let replace_arg = provision_case(ctx, "ephemeral-arg", false, true, ECONOMICAL_JSON, ephemeral_json, ["lab", "root@lab", "ephemeral"])
  assert replace_arg.code == 1
  assert rx"host retire --host h1".matches(replace_arg.stderr)
  assert replace_arg.requests.is_empty() and replace_arg.installed == null

  let reinstalled = provision_case(ctx, "reinstalled", false, true, ECONOMICAL_JSON, ECONOMICAL_JSON, ["lab", "root@lab"])
  assert reinstalled.code == 0, reinstalled.stderr
  assert rx"admin/hosts/h1/rotate".matches(reinstalled.requests.join("\n"))
}

test add_host_refuses_a_host_deployed_by_iac { |ctx|
  let ws = make_workspace(ctx, "add-host-refuse")
  let env: Record = { PATH: h.tool_path(ws.bin), STATS_URL: "" }
  let result = h.run_script(ctx.xsh_bin, ws.tree / "deploy/add-host.xsh", ["threadripper", "root@lab"], env, p".", b"")?
  assert result.code == 1
  assert rx"deployed by iac; run xsh tasks.xsh -- deploy-host --key ".matches(result.stderr)
  let leftovers: List[Str] = collect { for entry in fs.children(ws.tree / ".work/tmp")? { yield entry.name } }
  assert leftovers.is_empty()
}
