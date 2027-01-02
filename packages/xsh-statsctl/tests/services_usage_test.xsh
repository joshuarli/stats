use service_usage

type ReasonCase = {report: Str, expected: Str}

test freshness_and_null_retirement_match_node {
  let source = r"""
import {cgroupStatus, decodeHostCgroupReport} from '../../cloudflare/src/core/installation/service-cgroup.ts';
const now=2000000;
const cases=[
 {receivedAtMs:now-45000, sample:{services:[{name:'web'}]}},
 {receivedAtMs:now-45001, sample:{services:[{name:'web'}]}},
 {receivedAtMs:now-1000, retired:{atMs:null}, sample:{services:[{name:'web'}]}},
 {receivedAtMs:now-1000, staleAfterMs:5000, sample:{services:[{name:'web',unavailable:true}]}},
 {receivedAtMs:now-1000, sample:{services:[]}}
];
process.stdout.write(JSON.stringify(cases.map(value=>({report:JSON.stringify(value),expected:JSON.stringify(cgroupStatus({service:'web',unit:'web.service',reported:false,host:{report:decodeHostCgroupReport(value)},nowMs:now}))}))));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[ReasonCase])?
  let id = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let service = service_usage.Service(name: "web", hostIds: [id], unit: "web.service")
  for item in cases {
    let report = service_usage.report(json.decode(item.report)?)?
    let payload = service_usage.build([service], [], [], [service_usage.HostReport(host_id: id, report:)], "1h", 1, 2000000, true)?
    let groups = payload.get("hosts")?.require(List[Map[Any]])?
    let rows = groups[0].get("services")?.require(List[Map[Any]])?
    assert json.encode(rows[0].get("cgroup")?)? == json.encode(json.decode(item.expected)?)?
  }
}

proc usage_pair(machine: Bool) {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["services", "usage", "--window", "6h", "--origin", origin, @if machine { ["--json"] } else { [] }]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  let a = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let b = "h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  let services = f"""{{"services":[{{"name":"web","hostIds":["{a}"],"healthUrl":null,"unit":"web.service","createdAtMs":1}},{{"name":"cache","hostIds":["{a}","{b}"],"healthUrl":null,"unit":"cache.service","createdAtMs":1}},{{"name":"batch","hostIds":["{b}"],"healthUrl":null,"unit":null,"createdAtMs":1}},{{"name":"idle","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1}}]}}"""
  let hosts = f"""{{"hosts":[{{"hostId":"{a}","name":"webhost"}},{{"hostId":"{b}","name":"batchhost"}}]}}"""
  var outputs = []
  for command in commands {
    let child = process.spawn_duplex(command, lifetime: 10s)?
    for _ in range(6) {
      let connection = listener.accept(timeout: 5s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
      assert head != null
      let target = head.target
      var body = ""
      if target == "/api/v1/services" { body = services } else if target == "/api/v1/hosts" { body = hosts } else if target.starts_with(f"/api/v1/hosts/{a}/services?") {
        body = f"""{{"hostId":"{a}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1m","services":[{{"name":"web","points":[{{"atMs":1,"cpuCores":0.5,"memoryBytes":512,"ioBytesPerSec":0}},{{"atMs":2,"cpuCores":1.75,"memoryBytes":1048576,"ioBytesPerSec":0}}]}},{{"name":"cache","points":[{{"atMs":1,"cpuCores":0.1,"memoryBytes":null,"ioBytesPerSec":null}}]}}]}}"""
      } else if target.starts_with(f"/api/v1/hosts/{b}/services?") {
        body = f"""{{"hostId":"{b}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1h","services":[{{"name":"batch","points":[{{"atMs":1,"cpuCores":2,"memoryBytes":2097152,"ioBytesPerSec":0}}]}},{{"name":"cache","points":[]}}]}}"""
      } else if target == f"/api/v1/hosts/{b}/latest" { body = """{"receivedAtMs":1,"retired":{"atMs":1},"sample":{}}""" } else if target.ends_with("/latest") { body = """{"receivedAtMs":8000000000000000,"sample":{}}""" } else { fail f"unexpected request: {target}" }
      let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
      connection.close()
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let text = output as Str
    if machine {
      let envelope = json.decode(text)?.require(Map[Any])?
      let payload = envelope.get("payload")?.require(Map[Any])?.set("fromMs", 0).set("toMs", 0)
      outputs += [json.encode(envelope.set("generatedAtMs", 0).set("payload", payload))?]
    } else { outputs += [text.split("\n")[1..].join("\n")] }
    let status = wait child?
    assert status.ok
  }
  assert outputs[0] == outputs[1]
}

test service_usage_matches_node {
  usage_pair(false)
  usage_pair(true)
}

test service_usage_help_and_invalid_windows_match_node {
  for args in [["services", "usage", "--window", "bad"], ["services", "usage", "--bad"], ["services", "usage", "--window"]] {
    let options = [@args, "--origin", "http://127.0.0.1:1"]
    let actual = run.capture --text xsh statsctl.xsh -- @options
    let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @options
    assert actual.status.exit_code()? == 2 and reference.status.exit_code()? == 2
    assert actual.stdout == reference.stdout and actual.stderr == reference.stderr
  }
  let options = ["services", "usage", "--window", "bad", "--origin", "http://127.0.0.1:1", "--json"]
  let actual = run.capture --text xsh statsctl.xsh -- @options
  let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @options
  let got = json.decode(actual.stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
  let expected = json.decode(reference.stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
  assert actual.status.exit_code()? == 2 and reference.status.exit_code()? == 2
  assert actual.stderr == reference.stderr
  assert json.encode(got)? == json.encode(expected)?
  for args in [["help", "services", "usage"], ["services", "usage", "--help"]] {
    let help_actual = run.capture --text xsh statsctl.xsh -- @args
    let help_reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @args
    assert help_actual.status.ok and help_reference.status.ok and help_actual.stderr == help_reference.stderr
    let expected_help = help_reference.stdout.split("\nglobal options:\n")[0].replace("targets: orange origin and Node origin; exits 2 with unsupported_on_target on another target", with: "targets: authenticated loopback proxy")
    assert help_actual.stdout.split("\nglobal options:\n")[0] == expected_help
  }
  let duplicate = run.capture --text xsh statsctl.xsh -- services usage --window 1h --window 6h --origin http://127.0.0.1:1
  assert duplicate.status.exit_code()? == 2
  assert "cannot be repeated" in duplicate.stderr
}

proc reasons_pair(machine: Bool) {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let options = ["services", "usage", "--origin", origin, @if machine { ["--json"] } else { [] }]
  let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
  let a = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let b = "h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  let c = "h_cccccccccccccccccccccccccccccccc"
  let d = "h_dddddddddddddddddddddddddddddddd"
  let listing = f"""{{"services":[{{"name":"seen","hostIds":["{a}"],"healthUrl":null,"unit":"seen.service","createdAtMs":1}},{{"name":"gone","hostIds":["{a}"],"healthUrl":null,"unit":"gone.service","createdAtMs":1}},{{"name":"invalid","hostIds":["{a}"],"healthUrl":null,"unit":"invalid","createdAtMs":1}},{{"name":"missing","hostIds":["{a}"],"healthUrl":null,"unit":null,"createdAtMs":1}},{{"name":"mac","hostIds":["{b}"],"healthUrl":null,"unit":"mac.service","createdAtMs":1}},{{"name":"old","hostIds":["{c}"],"healthUrl":null,"unit":"old.service","createdAtMs":1}},{{"name":"unknown","hostIds":["{d}"],"healthUrl":null,"unit":"unknown.service","createdAtMs":1}},{{"name":"unplaced","hostIds":[],"healthUrl":null,"unit":null,"createdAtMs":1}}]}}"""
  let host_list = f"""{{"hosts":[{{"hostId":"{a}","name":"a"}},{{"hostId":"{b}","name":"b"}},{{"hostId":"{c}","name":"c"}},{{"hostId":"{d}","name":"d"}}]}}"""
  var outputs = []
  for command in commands {
    let child = process.spawn_duplex(command, lifetime: 15s)?
    for _ in range(10) {
      let connection = listener.accept(timeout: 5s)?
      var request = b""
      var head = net.parse_request_head(request)?
      while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
      assert head != null
      let target = head.target
      var code = 200
      var body = ""
      if target == "/api/v1/services" { body = listing } else if target == "/api/v1/hosts" { body = host_list } else if "/services?" in target {
        let host_id = target.split("/")[4]
        body = f"""{{"hostId":"{host_id}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1m","services":[]}}"""
      } else if target == f"/api/v1/hosts/{a}/latest" { body = """{"receivedAtMs":8000000000000000,"sample":{"services":[{"name":"seen"},{"name":"gone","unavailable":true}]}}""" } else if target == f"/api/v1/hosts/{b}/latest" { body = """{"receivedAtMs":8000000000000000,"sample":{"unavailable":["services"]}}""" } else if target == f"/api/v1/hosts/{c}/latest" { body = """{"receivedAtMs":1,"retired":{"atMs":1},"sample":{}}""" } else if target == f"/api/v1/hosts/{d}/latest" { code = 404; body = "{}" } else { fail f"unexpected request: {target}" }
      let response = f"HTTP/1.1 {code} fixture\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
      connection.send(bytes.from_text(response), timeout: 5s)
      connection.close()
    }
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let text = output as Str
    if machine {
      let envelope = json.decode(text)?.require(Map[Any])?
      let payload = envelope.get("payload")?.require(Map[Any])?.set("fromMs", 0).set("toMs", 0)
      outputs += [json.encode(envelope.set("generatedAtMs", 0).set("payload", payload))?]
    } else { outputs += [text.split("\n")[1..].join("\n")] }
    assert (wait child?).ok
  }
  if outputs[0] != outputs[1] { print f"xsh: {outputs[0]}\nnode: {outputs[1]}" }
  assert outputs[0] == outputs[1]
}

test missing_cgroup_reasons_match_node {
  reasons_pair(false)
  reasons_pair(true)
}

test unsupported_collation_fails_closed {
  let list = [service_usage.Service(name: "alpha", hostIds: [], unit: null), service_usage.Service(name: "éclair", hostIds: [], unit: null)]
  assert service_usage.build(list, [], [], [], "1h", 1, 2, true) is Err(_)
}

test host_limit_rejects_before_resource_reads {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let ids: List[Str] = collect {
    for i in range(201) {
      let suffix = f"{i}"
      yield "h_" + "0".repeat(32 - suffix.byte_len())? + suffix
    }
  }
  let services = json.encode({services: [{name: "a", hostIds: ids[..200], healthUrl: null, unit: null, createdAtMs: 1}, {name: "b", hostIds: ids[200..], healthUrl: null, unit: null, createdAtMs: 1}]})?
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", "services", "usage", "--origin", origin, "--json"], accept: [4]), lifetime: 10s)?
  for i in range(2) {
    let connection = listener.accept(timeout: 5s)?
    let request = connection.recv(4096, timeout: 5s)?
    let head = net.parse_request_head(request)?
    assert head != null
    assert head.target == (if i == 0 { "/api/v1/services" } else { "/api/v1/hosts" })
    let body = if i == 0 { services } else { """{"hosts":[]}""" }
    connection.send(bytes.from_text(f"HTTP/1.1 200 OK\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"), timeout: 5s)
    connection.close()
  }
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let envelope = json.decode(output as Str)?.require(Map[Any])?
  let failure = envelope.get("error")?.require(Map[Any])?
  assert failure.get("code")?.require(Str)? == "contract"
  assert failure.get("message")?.require(Str)? == "service usage exceeds the 200-host development limit"
  assert (wait child?).exit_code()? == 4
  assert listener.accept(timeout: 20ms) is Err(.Timeout)
}

test malformed_resource_responses_match_node_failure_classes {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let id = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let listing = f"""{{"services":[{{"name":"web","hostIds":["{id}"],"healthUrl":null,"unit":null,"createdAtMs":1}}]}}"""
  let valid = f"""{{"hostId":"{id}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1m","services":[{{"name":"web","points":[{{"atMs":1,"cpuCores":1,"memoryBytes":1,"ioBytesPerSec":1}}]}}]}}"""
  let bad_series = f"""{{"hostId":"{id}","fromMs":1,"toMs":2,"stepMs":60000,"resolution":"1m","services":[{{"name":"web","points":{{}}}}]}}"""
  for sample in [{body: "{}", suffix: "invalid service resources"}, {body: valid.replace("\"cpuCores\":1", with: "\"cpuCores\":-1"), suffix: "invalid resource level"}, {body: valid.replace("\"atMs\":1", with: "\"atMs\":-1"), suffix: "invalid resource time"}, {body: bad_series, suffix: "invalid service resource series"}] {
    let options = ["services", "usage", "--origin", origin, "--json"]
    let commands = [process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options], accept: [4]), process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [4])]
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      for i in range(3) {
        let connection = listener.accept(timeout: 5s)?
        let _ = connection.recv(4096, timeout: 5s)?
        let body = if i == 0 { listing } else if i == 1 { """{"hosts":[]}""" } else { sample.body }
        connection.send(bytes.from_text(f"HTTP/1.1 200 OK\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"), timeout: 5s)
        connection.close()
      }
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      let envelope = json.decode(output as Str)?.require(Map[Any])?
      let failure = envelope.get("error")?.require(Map[Any])?
      assert failure.get("code")?.require(Str)? == "contract"
      assert failure.get("message")?.require(Str)?.ends_with(sample.suffix)
      assert (wait child?).exit_code()? == 4
    }
  }
}

test service_resource_transport_errors_match_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let id = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let listing = f"""{{"services":[{{"name":"web","hostIds":["{id}"],"healthUrl":null,"unit":null,"createdAtMs":1}}]}}"""
  for fixture in [{status: 401, code: "unauthorized", exit: 3}, {status: 404, code: "not_found", exit: 4}, {status: 500, code: "http_500", exit: 4}] {
    let options = ["services", "usage", "--origin", origin, "--json"]
    let commands = [process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options], accept: [3, 4]), process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options], accept: [3, 4])]
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      for i in range(3) {
        let connection = listener.accept(timeout: 5s)?
        let _ = connection.recv(4096, timeout: 5s)?
        let body = if i == 0 { listing } else if i == 1 { """{"hosts":[]}""" } else { "{}" }
        let status = if i < 2 { 200 } else { fixture.status }
        connection.send(bytes.from_text(f"HTTP/1.1 {status} fixture\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"), timeout: 5s)
        connection.close()
      }
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      let envelope = json.decode(output as Str)?.require(Map[Any])?
      let failure = envelope.get("error")?.require(Map[Any])?
      assert failure.get("code")?.require(Str)? == fixture.code
      assert failure.get("message")?.require(Str)?.ends_with(f"answered {fixture.status}")
      assert (wait child?).exit_code()? == fixture.exit
    }
  }
}

test empty_service_list_matches_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for machine in [false, true] {
    let options = ["services", "usage", "--origin", origin, @if machine { ["--json"] } else { [] }]
    let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
    var outputs = []
    for command in commands {
      let child = process.spawn_duplex(command, lifetime: 10s)?
      for i in range(2) {
        let connection = listener.accept(timeout: 5s)?
        let _ = connection.recv(4096, timeout: 5s)?
        let body = if i == 0 { """{"services":[]}""" } else { """{"hosts":[]}""" }
        connection.send(bytes.from_text(f"HTTP/1.1 200 OK\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"), timeout: 5s)
        connection.close()
      }
      var output = b""
      while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
      let text = output as Str
      if machine {
        let envelope = json.decode(text)?.require(Map[Any])?
        let payload = envelope.get("payload")?.require(Map[Any])?.set("fromMs", 0).set("toMs", 0)
        outputs += [json.encode(envelope.set("generatedAtMs", 0).set("payload", payload))?]
      } else { outputs += [text] }
      assert (wait child?).ok
    }
    assert outputs[0] == outputs[1]
  }
}
