#!/usr/bin/env xsh
##! Read-only smoke test for a deployed Stats origin.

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
on SIGQUIT [env, fs, process, error] { die_signal("QUIT") }
e"STATS_SCRATCH_DIR" = ""
e"STATS_SCRATCH_PARENT" = ""

type RequestResult = {ok: Bool, code: Int, stdout: Str}

proc die_smoke(message: Str) {
  eprint f"FAIL: {message}"
  exit 1
}

proc exit_code(status: Status) -> Int {
  match status.shell_code() {
    Ok(code) => code
    Err(_) => 127
  }
}

proc request(work: Path, deadline: Int?, arguments: List[Str]) -> RequestResult {
  var limit = 10
  if let d = deadline {
    let now_out = run.capture --text date +%s
    let now = (now_out.stdout.trim()).parse_int() ?? 0
    let remaining = d - now
    if remaining <= 0 {
      return RequestResult(ok: false, code: 28, stdout: "")
    }
    if remaining < limit {
      limit = remaining
    }
  }
  let stdout_path = work / "request.stdout"
  var argv = ["curl", "--connect-timeout", "5", "--max-time", f"{limit}"]
  argv += arguments
  let plan = process.command_argv("curl", argv, stdout: stdout_path)
  let status = match process.run(plan) {
    Ok(value) => value
    Err(_) => { return RequestResult(ok: false, code: 127, stdout: "") }
  }
  let text = match stdout_path.read_text() {
    Ok(value) => value
    Err(_) => ""
  }
  let code = if status.ok { 0 } else { exit_code(status) }
  return RequestResult(ok: status.ok, code: code, stdout: text)
}

proc asset_refs(file: Path) -> List[Str] {
  let data = match file.read_bytes() {
    Ok(bytes) => bytes
    Err(_) => { return [] }
  }
  let pattern = "(src|href)=\"/assets/[^\"]+\""
  let matches = match regex.find_bytes(pattern, data, extended: true) {
    Ok(ranges) => ranges
    Err(_) => { return [] }
  }
  var found: List[Str] = []
  for range in matches {
    let text = data[range.start..range.end].utf8() ?? ""
    let quote = text.find("\"") ?? 0
    let last = text.count_chars() - 1
    if last > quote {
      found += [text[quote + 1..last]]
    }
  }
  let sorted = found |> sort()
  var unique: List[Str] = []
  for item in sorted {
    if unique.is_empty() or unique[unique.len() - 1] != item {
      unique += [item]
    }
  }
  return unique
}

proc dashboard_ok(base: Str, work: Path, deadline: Int?) -> Bool {
  let root_file = work / "root"
  let page = request(work, deadline, ["-sS", "-o", root_file.display(), "-w", "%{http_code}", base + "/"])
  if !page.ok {
    return false
  }
  if page.stdout.trim() != "200" {
    return false
  }
  let refs = asset_refs(root_file)
  if refs.is_empty() {
    return false
  }
  for path in refs {
    let result = request(work, deadline, ["-sS", "-o", "/dev/null", "-w", "%{http_code} %{content_type}", base + path])
    if !result.ok {
      return false
    }
    let line = result.stdout.trim()
    let space = line.find(" ")
    if space == null {
      return false
    }
    let asset_status = line[0..space]
    let asset_type = line[space + 1..]
    if asset_status != "200" {
      return false
    }
    if path.ends_with(".js") {
      if !asset_type.starts_with("text/javascript") {
        return false
      }
    } else if path.ends_with(".css") {
      if !asset_type.starts_with("text/css") {
        return false
      }
    } else if asset_type == "" {
      return false
    }
  }
  return true
}

proc expect(work: Path, deadline: Int?, want: Str, code: Str, label: Str, arguments: List[Str]) {
  let body = work / "body"
  var argv = ["-sS", "-o", body.display(), "-w", "%{http_code}"]
  argv += arguments
  let result = request(work, deadline, argv)
  if !result.ok {
    die_smoke(f"{label}: request failed")
  }
  let got = result.stdout.trim()
  if got != want {
    die_smoke(f"{label} returned {got}, expected {want}")
  }
  if code != "" {
      var matches = false
    match json.read(body) {
      Ok(value) => match value.require(Map[Any]) {
        Ok(map) => {
          if "error" in map {
            match map.get("error") {
              Ok(error_value) => match error_value.require(Map[Any]) {
                Ok(error_map) => {
                  if "code" in error_map {
                    let actual = match error_map.get("code") {
                      Ok(actual_value) => match actual_value.require(Str) {
                        Ok(text) => text
                        Err(_) => ""
                      }
                      Err(_) => ""
                    }
                    matches = actual == code
                  }
                }
                Err(_) => {}
              }
              Err(_) => {}
            }
          }
        }
        Err(_) => {}
      }
      Err(_) => {}
    }
    if !matches {
      die_smoke(f"{label}: error code is not {code}")
    }
  }
}

proc health_ok(file: Path) -> Bool {
  match json.read(file) {
    Ok(value) => match value.require(Map[Any]) {
      Ok(map) => {
        var status = ""
        var service = ""
        if "status" in map {
          status = match map.get("status") {
            Ok(item) => match item.require(Str) {
              Ok(text) => text
              Err(_) => ""
            }
            Err(_) => ""
          }
        }
        if "service" in map {
          service = match map.get("service") {
            Ok(item) => match item.require(Str) {
              Ok(text) => text
              Err(_) => ""
            }
            Err(_) => ""
          }
        }
        return (status == "ok" or status == "degraded") and service == "stats"
      }
      Err(_) => { return false }
    }
    Err(_) => { return false }
  }
}

let base_raw = env.get_or("STATS_URL", "")?
let base = if base_raw == "" { "https://stats.17166969.xyz" } else { base_raw }
let tmp_raw = env.get_or("TMPDIR", "")?
let tmp_base = if tmp_raw == "" { "/tmp" } else { tmp_raw }
let script = module.path() ?? process.script_path()?
let repo = script.parent().parent().resolve()?
let frame = repo / "fixtures/v2/frames/minimal.stb2"
let dashboard_dir = repo / "packages/xsh-dashboard"
let frame_kind = match frame.kind(follow_symlinks: true) {
  Ok(kind) => kind ?? ""
  Err(_) => ""
}
if frame_kind != "file" {
  die_smoke(f"missing {frame.display()}")
}
let fake = "nft_smokeSMOKEsmokeSMOKEsmokeSMOKEsmokeSMOKE000"
let ingest = base + "/ingest/v2/batches"
let media = "application/vnd.stats.ingest.v2"

let tmp_root = fs.open_root(Path(tmp_base))?
e"STATS_SCRATCH_PARENT" = Path(tmp_base).resolve()?.display()
with work_root = tmp_root.tempdir(prefix: "stats-smoke.")? {
  let work = work_root.host_path()?
  e"STATS_SCRATCH_DIR" = work.display()
  let headers = work / "headers"
  let health = work / "health"
  let health_request = request(work, null, ["-fsS", "-D", headers.display(), "-o", health.display(), base + "/health"])
  if !health_request.ok {
    die_smoke("health request failed")
  }
  if !health_ok(health) {
    die_smoke("health response is not this service")
  }
  let headers_text = match headers.read_text() {
    Ok(text) => text
    Err(_) => ""
  }
  let header_patterns = [
    "content-security-policy:.*frame-ancestors 'none'",
    "x-frame-options: DENY",
    "x-content-type-options: nosniff",
    "cache-control: no-store",
  ]
  for pattern in header_patterns {
    let compiled = match regex.compile("(?mi)^" + pattern) {
      Ok(value) => value
      Err(_) => { die_smoke(f"missing or wrong header: {pattern}"); regex.compile("^$")? }
    }
    if !compiled.matches(headers_text) {
      die_smoke(f"missing or wrong header: {pattern}")
    }
  }

  let frame_arg = "@" + frame.display()
  expect(work, null, "405", "invalid_request", "GET /ingest/v2/batches", [ingest])
  expect(work, null, "410", "gone", "POST /ingest/v1/batches", ["-X", "POST", "-H", "Content-Type: application/json", "--data", "{}", base + "/ingest/v1/batches"])
  expect(work, null, "401", "unauthorized", "unauthenticated STB2 POST", ["-X", "POST", "-H", f"Content-Type: {media}", "--data-binary", frame_arg, ingest])
  expect(work, null, "415", "invalid_request", "JSON POST to the v2 route", ["-X", "POST", "-H", f"Authorization: Bearer {fake}", "-H", "Content-Type: application/json", "--data", "{}", ingest])
  let old_version = work / "old-version"
  old_version.write(bytes.from_ints([83, 84, 66, 50, 1])?)?
  expect(work, null, "400", "unknown_version", "STB2 frame with version 1", ["-X", "POST", "-H", f"Authorization: Bearer {fake}", "-H", f"Content-Type: {media}", "--data-binary", "@" + old_version.display(), ingest])
  expect(work, null, "401", "unauthorized", "valid STB2 frame with an unknown token", ["-X", "POST", "-H", f"Authorization: Bearer {fake}", "-H", f"Content-Type: {media}", "--data-binary", frame_arg, ingest])

  let api_status_result = request(work, null, ["-sS", "-o", "/dev/null", "-w", "%{http_code}", base + "/api/v1/hosts"])
  if !api_status_result.ok {
    exit api_status_result.code
  }
  let api_status = api_status_result.stdout.trim()
  if api_status != "200" {
    die_smoke(f"GET /api/v1/hosts returned {api_status}; run the smoke from a tailnet device so the gateway asserts its identity")
  }

  let start_output = run.capture --text date +%s
  if !start_output.status.ok {
    exit exit_code(start_output.status)
  }
  let dashboard_deadline = ((start_output.stdout.trim()).parse_int() ?? 0) + 90
  var dashboard = dashboard_ok(base, work, dashboard_deadline)
  while !dashboard {
    let now_output = run.capture --text date +%s
    let now = (now_output.stdout.trim()).parse_int() ?? 0
    if now >= dashboard_deadline {
      die_smoke(f"the dashboard at {base} did not serve the assets its entry page references within 90s")
    }
    let sleep_status = run.status sleep 5
    if !sleep_status.ok {
      exit exit_code(sleep_status)
    }
    dashboard = dashboard_ok(base, work, dashboard_deadline)
  }

  for path in asset_refs(work / "root") {
    let served = work / "asset"
    if !request(work, null, ["-fsS", "-o", served.display(), base + path]).ok { die_smoke(f"{path}: request failed") }
    let local = fp"{dashboard_dir.display()}{path}"
    if !local.exists()? or served.read_bytes()? != local.read_bytes()? {
      die_smoke(f"{base}{path} differs from this checkout; deploy it with xsh tasks.xsh -- stats-deploy")
    }
  }

  print f"OK: {base} answers with security headers, the tailnet identity path, the binary ingest v2 route (v1 is gone), and the dashboard entry assets"
}?
