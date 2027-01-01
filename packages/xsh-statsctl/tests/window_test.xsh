use host_use

test usage_preserves_gaps_and_identifies_constraints {
  let input = json.decode("""{"hostId":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fromMs":1,"toMs":2,"bucketMs":60000,"buckets":1,"coveredMs":100,"expectedMs":200,"cpuCount":4,"memoryBytes":null,"cpuUsedPct":{"mean":80,"peak":95},"cpuStealPct":null,"cpuWaitingPct":null,"memoryUsedPct":null,"memoryWaitingPct":null,"ioWaitingPct":null,"disk":null,"filesystem":null,"network":null,"unavailable":["disk"]}""")?
  let usage = host_use.decode(input, "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")?
  assert usage.get("coverage")?.require(Float)? == 0.5
  let constraints = usage.get("constraints")?.require(List[Map[Any]])?
  assert constraints.len() == 1
  assert constraints[0].get("resource")?.require(Str)? == "cpuUsedPct"
  assert usage.get("disk")?.require(Any)? == null
  assert host_use.decode(input, "h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb") is Err(_)
  let invalid = json.decode("""{"hostId":"h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","fromMs":1,"toMs":2,"bucketMs":60000,"buckets":1,"coveredMs":100,"expectedMs":200,"cpuUsedPct":{"mean":1e400,"peak":95},"cpuStealPct":null,"cpuWaitingPct":null,"memoryUsedPct":null,"memoryWaitingPct":null,"ioWaitingPct":null,"disk":null,"filesystem":null,"network":null,"unavailable":[]}""")
  if let Ok(value) = invalid { assert host_use.decode(value, "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") is Err(_) }
}

test window_matches_node_through_loopback {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let host = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let list = f"""{{"hosts":[{{"hostId":"{host}","name":"box","createdAtMs":1,"lastReceivedAtMs":null,"revoked":false,"online":false}}],"retiredHosts":0}}"""
  let usage = f"""{{"hostId":"{host}","fromMs":1.0,"toMs":2,"bucketMs":60000,"buckets":1,"coveredMs":100,"expectedMs":200,"cpuCount":4,"memoryBytes":null,"cpuUsedPct":{{"mean":80.5,"peak":1e21}},"cpuStealPct":null,"cpuWaitingPct":null,"memoryUsedPct":null,"memoryWaitingPct":null,"ioWaitingPct":null,"disk":null,"filesystem":null,"network":{{"id":"eth0","bytesPerSec":{{"mean":1150,"peak":1250}},"faultsPerSec":{{"mean":0,"peak":0}}}},"unavailable":["disk"]}}"""
  for machine in [false, true] {
    let options = ["hosts", "--window", "1h", "--origin", origin, @if machine { ["--json"] } else { [] }]
    let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
    let outputs: List[Str] = collect {
      for command in commands {
        let child = process.spawn_duplex(command, lifetime: 10s)?
        for i in range(2) {
          let connection = listener.accept(timeout: 5s)?
          var request = b""
          var head = net.parse_request_head(request)?
          while head == null {
            request = bytes.concat([request, connection.recv(4096, timeout: 5s)?])
            head = net.parse_request_head(request)?
          }

          assert head != null
          if i == 0 {
            assert head.target == "/api/v1/hosts"
          } else {
            assert head.target.starts_with(f"/api/v1/hosts/{host}/usage?fromMs=")
          }

          let body = if i == 0 { list } else { usage }
          let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
          connection.send(bytes.from_text(response), timeout: 5s)
        }

        var output = b""
        while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
        let text = output as Str
        if machine {
          yield json.encode(json.decode(text)?.require(Map[Any])?.set("generatedAtMs", 0))?
        } else {
          yield text
        }

        let status = wait child?
        assert status.ok
      }
    }
    assert outputs[0] == outputs[1]
  }
}

test window_retirement_and_read_limit_match_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let live: List[Map[Any]] = collect {
    for i in range(51) {
      let suffix = f"{i}"
      let id = "h_" + "0".repeat(32 - suffix.byte_len())? + suffix
      yield {hostId: id, name: "box", createdAtMs: 1, lastReceivedAtMs: null, revoked: false, online: false}
    }
  }
  let retired = {hostId: "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", name: "old", createdAtMs: 1, lastReceivedAtMs: null, revoked: true, online: false, retired: {atMs: 9007199254740000, reason: "done"}}
  let listing = json.encode({hosts: live, retiredHosts: 1})?
  let page = json.encode({hosts: [retired], next: "more"})?
  let options = ["hosts", "--window", "1h", "--origin", origin, "--json"]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  var outputs = []
  for command in commands {
    let child = process.spawn_duplex(command, lifetime: 30s)?
    for i in range(52) {
      let connection = listener.accept(timeout: 5s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
      assert head != null
      var body = listing
      if i == 0 { assert head.target == "/api/v1/hosts" } else if i == 1 {
        assert head.target == "/api/v1/hosts/retired?"
        body = page
      } else {
        let id = live[i - 2].get("hostId")?.require(Str)?
        assert head.target.starts_with(f"/api/v1/hosts/{id}/usage?fromMs=")
        body = f"""{{"hostId":"{id}","fromMs":1,"toMs":2,"bucketMs":60000,"buckets":0,"coveredMs":0,"expectedMs":0,"cpuCount":null,"memoryBytes":null,"cpuUsedPct":null,"cpuStealPct":null,"cpuWaitingPct":null,"memoryUsedPct":null,"memoryWaitingPct":null,"ioWaitingPct":null,"disk":null,"filesystem":null,"network":null,"unavailable":[]}}"""
      }
      let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let envelope = json.decode(output as Str)?.require(Map[Any])?
    let warnings = envelope.get("warnings")?.require(List[Map[Any]])?
    assert warnings.len() == 2
    outputs += [json.encode(envelope.set("generatedAtMs", 0))?]
    let status = wait child?
    assert status.ok
  }
  assert outputs[0] == outputs[1]
}

test invalid_window_options_match_node {
  for options in [["--window", "2h"], ["--window", "1h", "--retired"], ["--window", "1h", "--limit", "2"], ["--window", "1h", "--before", "x"]] {
    let flags = ["hosts", @options, "--origin", "http://127.0.0.1:1", "--json"]
    let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @flags], accept: [2]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @flags], accept: [2])]
    let errors: List[Str] = collect {
      for command in commands {
        let child = process.spawn_duplex(command, lifetime: 10s)?
        var output = b""
        while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
        let envelope = json.decode(output as Str)?.require(Map[Any])?
        yield json.encode(envelope.get("error")?)?
        let status = wait child?
        assert status.exit_code()? == 2
      }
    }
    assert errors[0] == errors[1]
  }
}

test usage_response_failures_match_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let host = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let listing = f"""{{"hosts":[{{"hostId":"{host}","name":"box","createdAtMs":1,"lastReceivedAtMs":null,"revoked":false,"online":false}}]}}"""
  let valid = f"""{{"hostId":"{host}","fromMs":1,"toMs":2,"bucketMs":60000,"buckets":1,"coveredMs":1,"expectedMs":1,"cpuUsedPct":null,"cpuStealPct":null,"cpuWaitingPct":null,"memoryUsedPct":null,"memoryWaitingPct":null,"ioWaitingPct":null,"disk":null,"filesystem":null,"network":null,"unavailable":[]}}"""
  let wrong = valid.replace(host, with: "h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
  let bad_level = valid.replace("\"cpuUsedPct\":null", with: "\"cpuUsedPct\":{}")
  let wide_level = valid.replace("\"cpuUsedPct\":null", with: "\"cpuUsedPct\":{\"mean\":1e400,\"peak\":0}")
  let wide_memory = valid.replace("\"memoryUsedPct\":null", with: "\"note\":\"☃\",\"memoryUsedPct\":{\"mean\":0,\"peak\":-2.5e+401}")
  for fixture in [
    {body: "{}", code: "contract", suffix: "invalid host usage"},
    {body: bad_level, code: "contract", suffix: "invalid cpuUsedPct"},
    {body: wide_level, code: "contract", suffix: "invalid cpuUsedPct"},
    {body: wide_memory, code: "contract", suffix: "invalid memoryUsedPct"},
    {body: wide_level + "]", code: "malformed_json", suffix: "did not return valid JSON"},
    {body: wrong, code: "contract", suffix: "described h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
  ] {
    let options = ["hosts", "--window", "1h", "--origin", origin, "--json"]
    let commands = [process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options], accept: [4]), process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [4])]
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      for i in range(2) {
        let connection = listener.accept(timeout: 5s)?
        let _ = connection.recv(4096, timeout: 5s)?
        let body = if i == 0 { listing } else { fixture.body }
        let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
        connection.send(bytes.from_text(response), timeout: 5s)
      }
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      let envelope = json.decode(output as Str)?.require(Map[Any])?
      let failure = envelope.get("error")?.require(Map[Any])?
      assert failure.get("code")?.require(Str)? == fixture.code
      assert failure.get("message")?.require(Str)?.ends_with(fixture.suffix)
      let status = wait child?
      assert status.exit_code()? == 4
    }
  }
}
