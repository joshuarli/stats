##! Loopback differential tests for the rollout command; no credentials or inherited environment.
use rollout

pure project(id: Str, worker: Str) -> Str {
  f"""{{"id":"{id}","name":"fixture","worker":"{worker}","workerBilling":"requests-and-cpu","buckets":[],"durableObjectNamespaces":[],"d1Databases":[],"probes":[],"collector":{{"lastRunAtMs":null,"lastSuccessAtMs":null,"lastError":null,"stale":false}}}}"""
}
pure deployment(id: Str, at: Int) -> Str {
  f"""{{"id":"{id}","atMs":{at},"source":"api","message":null,"deferred":false,"versions":[{{"id":"00000000-0000-4000-8000-000000000099","percentage":100}}]}}"""
}
pure impact(id: Str, at: Int, expired: Bool) -> Str {
  let state = if expired { "expired" } else { "measured" }
  f"""{{"rolloutId":"{id}","atMs":{at},"previousRolloutId":null,"introduced":["new"],"state":"{state}","baselineMs":3600000,"newIssues":[{{"fingerprint":"f","name":"TypeError","operation":null,"frame":null,"occurrences":2,"firstAtMs":1}}],"regressions":[],"versions":[{{"version":"new","label":"v2","introduced":true,"requests":1,"failed":0}}],"routes":[]}}"""
}
pure history(id: Str, enabled: Bool, entries: List[Str]) -> Str {
  f"""{{"projectId":"{id}","worker":"stats","enabled":{enabled},"sync":null,"versions":[],"deployments":[{entries.join(",")}]}}"""
}
proc plan(node: Bool, options: List[Str], target = "") -> Result[Command, Error] {
  let scratch = f"{fs.cwd()?}/../../.work/tmp"
  let envs = {HOME: scratch, XDG_CACHE_HOME: scratch, TMPDIR: scratch, STATSCTL_TARGET: target}
  if node {
    process.command_argv(process.which("node")?, ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options], env: envs, env_clear: true)
  } else {
    process.command_argv(process.which("xsh")?, ["xsh", "statsctl.xsh", "--", @options], env: envs, env_clear: true)
  }
}
proc read_head(connection: TcpConnection) -> Result[Str, Error] {
  var received = b""
  var head = net.parse_request_head(received)?
  while head == null { received = bytes.concat([received, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(received)? }
  guard head != null else { fail "no HTTP head" }
  Ok(head.target)
}
proc reply(connection: TcpConnection, body: Str, status = 200) {
  let response = f"HTTP/1.1 {status} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  connection.send(bytes.from_text(response), timeout: 5s)
  connection.close()
}
type Output = {stdout: Str, stderr: Str, exit: Int}
proc finish(child: ProcessHandle) -> Result[Output, Error] {
  var stdout = b""
  var stderr = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { stdout = bytes.concat([stdout, part]) }
  while let part = child.read_stderr(65536, timeout: 5s)? { stderr = bytes.concat([stderr, part]) }
  let status = wait child?
  Ok(Output(stdout: stdout as Str, stderr: stderr as Str, exit: status.exit_code()?))
}
proc normal(text: Str) -> Result[Map[Any], Error] {
  let doc = json.decode(text)?.require(Map[Any])?
  let payload = doc.get("payload")?.require(Map[Any])?
  let from = payload.get("startedFromMs")?.require(Int)?
  let to = payload.get("startedToMs")?.require(Int)?
  assert to - from == 21 * 3600000
  let windows = doc.get("windows")?.require(List[Map[Any]])?
  assert windows.len() == 1 and windows[0].get("fromMs")?.require(Int)? == from and windows[0].get("toMs")?.require(Int)? == to
  Ok(doc.set("generatedAtMs", 0).set("windows", []).set("payload", payload.set("startedFromMs", 0).set("startedToMs", 0)))
}

test cli_rollouts_match_node_with_disabled_expired_and_findings {
  let a = "00000000-0000-4000-8000-000000000001"
  let b = "00000000-0000-4000-8000-000000000002"
  let old = "00000000-0000-4000-8000-000000000003"
  let young = "00000000-0000-4000-8000-000000000004"
  let at = time.now() - 5 * 3600000
  let projects = "[" + project("z-stats", "stats") + "," + project("a-discover", "discover") + "]"
  let entries = [deployment(b, at), deployment(young, at + 4 * 3600000), deployment(a, at), deployment(old, at - 25 * 3600000)]
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["observe", "rollouts", "--origin", origin, "--json"]
  let outputs: List[Map[Any]] = collect {
    for node in [false, true] {
      let child = process.spawn_duplex(plan(node, options)?, lifetime: 20s)?
      let paths = ["/api/v1/projects", "/api/v1/projects/a-discover/deployments", "/api/v1/projects/z-stats/deployments", f"/api/observe/stats/rollouts/{a}/impact", f"/api/observe/stats/rollouts/{b}/impact"]
      let bodies = [projects, history("a-discover", false, []), history("z-stats", true, entries), impact(a, at, false), impact(b, at, true)]
      for i in range(paths.len()) {
        let connection = listener.accept(timeout: 5s)?
        assert read_head(connection)? == paths[i]
        reply(connection, bodies[i])
      }
      let output = finish(child)?
      assert output.exit == 8 and output.stderr == "", output.stderr
      yield normal(output.stdout)?
      assert listener.accept(timeout: 20ms) is Err(.Timeout)
    }
  }
  assert json.encode(outputs[0])? == json.encode(outputs[1])?
}

test cli_empty_text_and_auth_failures_match_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for code in [200, 401, 404, 302] {
    let results: List[Output] = collect {
      for node in [false, true] {
        let options = ["observe", "rollouts", "--origin", origin, @if code == 200 { [] } else { ["--json"] }]
        let child = process.spawn_duplex(plan(node, options)?, lifetime: 10s)?
        let connection = listener.accept(timeout: 5s)?
        assert read_head(connection)? == "/api/v1/projects"
        reply(connection, if code == 200 { "[]" } else { "{}" }, code)
        yield finish(child)?
      }
    }
    assert results[0].exit == (if code == 200 { 0 } else if code in [401, 302] { 3 } else { 4 })
    assert results[0].exit == results[1].exit and results[0].stderr == results[1].stderr
    if code == 200 {
      assert results[0].stdout.split("): ")[1] == results[1].stdout.split("): ")[1]
    } else {
      let left = json.decode(results[0].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
      let right = json.decode(results[1].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
      assert json.encode(left)? == json.encode(right)?
    }
  }
}

test help_dispatch_options_and_target_errors {
  let origin = "http://127.0.0.1:1"
  for node in [false, true] {
    let help = process.spawn_duplex(plan(node, ["observe", "rollouts", "--origin", origin, "--help"])?, lifetime: 10s)?
    let rendered = finish(help)?
    assert rendered.exit == 0 and "usage: statsctl observe rollouts" in rendered.stdout
    assert "--settle" in rendered.stdout and "--within" in rendered.stdout and "access: read-only" in rendered.stdout
    assert "orange" in rendered.stdout and "stats" in rendered.stdout and "discover-preview" in rendered.stdout
  }
  for flags in [["--settle", "0m"], ["--within", "10000d"], ["--settle", "24h", "--within", "24h"], ["--project", "unknown"]] {
    let outputs: List[Output] = collect {
      for node in [false, true] {
        let options = ["observe", "rollouts", "--origin", origin, "--json", @flags]
        let child = process.spawn_duplex(plan(node, options)?, lifetime: 10s)?
        yield finish(child)?
      }
    }
    assert outputs[0].exit == 2 and outputs[1].exit == 2
    assert outputs[0].stderr == outputs[1].stderr
    let a = json.decode(outputs[0].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
    let b = json.decode(outputs[1].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
    assert json.encode(a)? == json.encode(b)?
  }
  for target in ["node", "bad"] {
    let outputs: List[Output] = collect {
      for node in [false, true] {
        let child = process.spawn_duplex(plan(node, ["observe", "rollouts", "--origin", origin, "--json"], target)?, lifetime: 10s)?
        yield finish(child)?
      }
    }
    assert outputs[0].exit == 2 and outputs[1].exit == 2 and outputs[0].stderr == outputs[1].stderr
    let a = json.decode(outputs[0].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
    let b = json.decode(outputs[1].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
    assert json.encode(a)? == json.encode(b)?
  }
}

test project_filter_and_absence_match_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for selected in ["stats", "discover"] {
    let outputs: List[Output] = collect {
      for node in [false, true] {
        let child = process.spawn_duplex(plan(node, ["observe", "rollouts", "--origin", origin, "--project", selected, "--json"])?, lifetime: 10s)?
        let connection = listener.accept(timeout: 5s)?
        assert read_head(connection)? == "/api/v1/projects"
        reply(connection, "[" + project("stats", "stats") + "]")
        if selected == "stats" {
          let history_connection = listener.accept(timeout: 5s)?
          assert read_head(history_connection)? == "/api/v1/projects/stats/deployments"
          reply(history_connection, history("stats", true, []))
        }
        yield finish(child)?
        assert listener.accept(timeout: 20ms) is Err(.Timeout)
      }
    }
    assert outputs[0].exit == outputs[1].exit and outputs[0].stderr == outputs[1].stderr
    if selected == "stats" {
      assert outputs[0].exit == 0
      assert json.encode(normal(outputs[0].stdout)?)? == json.encode(normal(outputs[1].stdout)?)?
    } else {
      assert outputs[0].exit == 2
      let a = json.decode(outputs[0].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
      let b = json.decode(outputs[1].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
      assert json.encode(a)? == json.encode(b)?
    }
  }
}

test impact_failure_and_contract_fail_closed {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let id = "00000000-0000-4000-8000-000000000001"
  let at = time.now() - 5 * 3600000
  for code in [200, 401, 404] {
    let results: List[Output] = collect {
      for node in [false, true] {
        let child = process.spawn_duplex(plan(node, ["observe", "rollouts", "--origin", origin, "--json"])?, lifetime: 10s)?
        let paths = ["/api/v1/projects", "/api/v1/projects/stats/deployments", f"/api/observe/stats/rollouts/{id}/impact"]
        let bodies = ["[" + project("stats", "stats") + "]", history("stats", true, [deployment(id, at)]), if code == 200 { impact(id, at, false).replace("\"state\":\"measured\"", with: "\"state\":\"unknown\"") } else { "{}" }]
        for i in range(paths.len()) {
          let connection = listener.accept(timeout: 5s)?
          assert read_head(connection)? == paths[i]
          reply(connection, bodies[i], if i == 2 { code } else { 200 })
        }
        yield finish(child)?
      }
    }
    assert results[0].exit == (if code == 401 { 3 } else { 4 }) and results[1].exit == results[0].exit
    let left = json.decode(results[0].stdout)?.require(Map[Any])?
    let right = json.decode(results[1].stdout)?.require(Map[Any])?
    assert left.get("error")?.require(Map[Any])?.get("code")? == right.get("error")?.require(Map[Any])?.get("code")?
    assert !("payload" in left) and !("payload" in right)
    if code != 200 { assert results[0].stderr == results[1].stderr }
  }
}

test transient_retry_and_body_limit {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for oversized in [false, true] {
    let outputs: List[Output] = collect {
      for node in [false, true] {
        let child = process.spawn_duplex(plan(node, ["observe", "rollouts", "--origin", origin, "--json"])?, lifetime: 20s)?
        let attempts = if oversized { 1 } else { 3 }
        for i in range(attempts) {
          let connection = listener.accept(timeout: 5s)?
          assert read_head(connection)? == "/api/v1/projects"
          if oversized { reply(connection, " ".repeat(1048577)?) } else { reply(connection, if i < 2 { "{}" } else { "[]" }, if i < 2 { 503 } else { 200 }) }
        }
        yield finish(child)?
      }
    }
    assert outputs[0].exit == (if oversized { 4 } else { 0 }) and outputs[1].exit == outputs[0].exit
    assert outputs[0].stderr == outputs[1].stderr
    if oversized {
      let left = json.decode(outputs[0].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
      let right = json.decode(outputs[1].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
      assert json.encode(left)? == json.encode(right)?
    } else { assert json.encode(normal(outputs[0].stdout)?)? == json.encode(normal(outputs[1].stdout)?)? }
  }
}

test unsupported_status_and_pagination_options_rejected {
  for flag in ["--status", "--before", "--limit"] {
    for node in [false, true] {
      let child = process.spawn_duplex(plan(node, ["observe", "rollouts", "--origin", "http://127.0.0.1:1", flag, "x"])?, lifetime: 10s)?
      let output = finish(child)?
      assert output.exit == 2 and "Unknown option" in output.stderr
    }
  }
}

test interrupt_during_impact_does_not_emit_partial_report { |ctx|
  let work = test.temp_dir(ctx, name: "rollout-signal")?
  let scratch = f"{fs.cwd()?}/../../.work/tmp"
  for signal in ["INT", "TERM"] {
    let listener = net.listen("127.0.0.1", 0)?
    let origin = f"http://127.0.0.1:{listener.port}"
    let output = work / f"{signal}.out"
    let errors = work / f"{signal}.err"
    let command = process.command_argv(process.which("xsh")?, ["xsh", "statsctl.xsh", "--", "observe", "rollouts", "--origin", origin, "--json"], env_clear: true, env: {HOME: scratch, XDG_CACHE_HOME: scratch}, stdout: output, stderr: errors)
    let child = spawn command ?
    var reaped = false
    defer { if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) } }
    let id = "00000000-0000-4000-8000-000000000001"
    let at = time.now() - 5 * 3600000
    let first = listener.accept(timeout: 5s)?
    assert read_head(first)? == "/api/v1/projects"
    reply(first, "[" + project("stats", "stats") + "]")
    let second = listener.accept(timeout: 5s)?
    assert read_head(second)? == "/api/v1/projects/stats/deployments"
    reply(second, history("stats", true, [deployment(id, at)]))
    let third = listener.accept(timeout: 5s)?
    defer third.close()
    assert read_head(third)? == f"/api/observe/stats/rollouts/{id}/impact"
    process.kill(child.pid, signal:)
    guard let result = process.wait_timeout([child], 3s)? else { fail f"still waiting after SIG{signal}" }
    reaped = true
    let number = if signal == "INT" { 2 } else { 15 }
    assert result.status.signaled() and result.status.signal_number()? == number
    assert output.read_text()? == "" and errors.read_text()? == "interrupted\n"
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
  }
}


test exact_window_endpoints_and_tie_order {
  let span = rollout.window("3h", "24h", 1700018000000)?
  let {startedFromMs: start, startedToMs: end, ..} = span
  let entries: List[Map[Any]] = [
    {id: "after", atMs: end + 1}, {id: "b", atMs: start}, {id: "last", atMs: end},
    {id: "before", atMs: start - 1}, {id: "a", atMs: start},
  ]
  let selected = rollout.due(entries, span)?
  assert [entry.get("id")?.require(Str)? for entry in selected] == ["a", "b", "last"]
}

test rollout_history_caps {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let at = time.now() - 30 * 86400000
  let entries: List[Str] = collect {
    for i in range(1001) {
      let number = f"{i}"
      let suffix = "0".repeat(12 - number.byte_len())? + number
      yield deployment("00000000-0000-4000-8000-" + suffix, at)
    }
  }
  for count in [1000, 1001] {
    let outputs: List[Output] = collect {
      for node in [false, true] {
        let child = process.spawn_duplex(plan(node, ["observe", "rollouts", "--origin", origin, "--json"])?, lifetime: 50s)?
        let first = listener.accept(timeout: 5s)?
        assert read_head(first)? == "/api/v1/projects"
        reply(first, "[" + project("stats", "stats") + "]")
        let second = listener.accept(timeout: 5s)?
        assert read_head(second)? == "/api/v1/projects/stats/deployments"
        reply(second, history("stats", true, entries[..count]))
        yield finish(child)?
      }
    }
    assert outputs[0].exit == (if count == 1000 { 0 } else { 4 }) and outputs[1].exit == outputs[0].exit
    if count == 1000 { assert json.encode(normal(outputs[0].stdout)?)? == json.encode(normal(outputs[1].stdout)?)? } else { assert outputs[0].stderr == outputs[1].stderr }
  }
}

test finding_text_and_warnings_match_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let id = "00000000-0000-4000-8000-000000000001"
  let at = time.now() - 5 * 3600000
  let results: List[Output] = collect {
    for node in [false, true] {
      let child = process.spawn_duplex(plan(node, ["observe", "rollouts", "--origin", origin])?, lifetime: 10s)?
      let paths = ["/api/v1/projects", "/api/v1/projects/a/deployments", "/api/v1/projects/b/deployments", f"/api/observe/stats/rollouts/{id}/impact"]
      let bodies = ["[" + project("a", "discover") + "," + project("b", "stats") + "]", history("a", false, []), history("b", true, [deployment(id, at)]), impact(id, at, false)]
      for i in range(paths.len()) {
        let connection = listener.accept(timeout: 5s)?
        assert read_head(connection)? == paths[i]
        reply(connection, bodies[i])
      }
      yield finish(child)?
    }
  }
  assert results[0].exit == 8 and results[1].exit == 8 and results[0].stderr == results[1].stderr
  assert results[0].stdout.split("): ")[1] == results[1].stdout.split("): ")[1]
  assert "new issue: TypeError (2 occurrences)" in results[0].stdout
  assert "deployments_not_enabled" in results[0].stderr
}

test total_impact_bound_stops_before_next_batch {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let at = time.now() - 5 * 3600000
  let ids: List[Str] = collect {
    for i in range(501) {
      let number = f"{i}"
      yield "00000000-0000-4000-8000-" + "0".repeat(12 - number.byte_len())? + number
    }
  }
  let entries = [deployment(id, at) for id in ids]
  let child = process.spawn_duplex(plan(false, ["observe", "rollouts", "--origin", origin, "--json"])?, lifetime: 90s)?
  let first = listener.accept(timeout: 5s)?
  assert read_head(first)? == "/api/v1/projects"
  reply(first, "[" + project("a", "stats") + "," + project("b", "discover") + "]")
  let next = listener.accept(timeout: 5s)?
  assert read_head(next)? == "/api/v1/projects/a/deployments"
  reply(next, history("a", true, entries))
  for id in ids {
    let connection = listener.accept(timeout: 5s)?
    assert read_head(connection)? == f"/api/observe/stats/rollouts/{id}/impact"
    reply(connection, impact(id, at, true))
  }
  let last = listener.accept(timeout: 5s)?
  assert read_head(last)? == "/api/v1/projects/b/deployments"
  reply(last, history("b", true, entries[..500]))
  let output = finish(child)?
  assert output.exit == 4 and "1000-impact development limit" in output.stderr
  let doc = json.decode(output.stdout)?.require(Map[Any])?
  assert !("payload" in doc) and doc.get("error")?.require(Map[Any])?.get("code")?.require(Str)? == "contract"
  assert listener.accept(timeout: 20ms) is Err(.Timeout)
}

test unsafe_project_id_fails_before_history_request {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let child = process.spawn_duplex(plan(false, ["observe", "rollouts", "--origin", origin, "--json"])?, lifetime: 10s)?
  let connection = listener.accept(timeout: 5s)?
  assert read_head(connection)? == "/api/v1/projects"
  reply(connection, "[" + project("../escape", "stats") + "]")
  let output = finish(child)?
  assert output.exit == 4 and "unsupported project id" in output.stderr
  assert listener.accept(timeout: 20ms) is Err(.Timeout)
}

test existing_project_dispatch_remains_available {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let outputs: List[Output] = collect {
    for node in [false, true] {
      let child = process.spawn_duplex(plan(node, ["projects", "--origin", origin, "--json"])?, lifetime: 10s)?
      let connection = listener.accept(timeout: 5s)?
      assert read_head(connection)? == "/api/v1/projects"
      reply(connection, "[" + project("stats", "stats") + "]")
      yield finish(child)?
    }
  }
  assert outputs[0].exit == 0 and outputs[1].exit == 0 and outputs[0].stderr == outputs[1].stderr
  let a = json.decode(outputs[0].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
  let b = json.decode(outputs[1].stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
  assert json.encode(a)? == json.encode(b)?
}
