use cycle
use runner-check as runner_check

# The incumbent checker accepts the same local HTTP fixtures as XSH.
const NODE_ORACLE = r"""
const [mode, url] = process.argv.slice(1);
process.argv[1] = './deploy/observer/runner-health.xsh';
const { runnerCheck } = await import('./deploy/observer/observer.mjs');
const demand = mode === 'observe' ? () => ({queued: 0, stalled: [], warming: false})
  : mode === 'stalled' ? () => ({queued: 2, stalled: [{lane: 'pilot', reason: 'demand unseen'}], warming: true})
  : undefined;
console.log(JSON.stringify(await runnerCheck(url, demand)));
"""

const CHILD = r"""
use cycle
use runner-check as runner_check

proc stub(policy: Any, status: Map[Any]) -> Result[Map[Any], Error] {
  Ok({queued: 0, stalled: [], warming: false})
}

proc stalled_stub(policy: Any, status: Map[Any]) -> Result[Map[Any], Error] {
  Ok({queued: 2, stalled: [{lane: "pilot", reason: "demand unseen"}], warming: true})
}

cli main(mode: Str, url: Str) {
  let result = if mode == "observe" {
    runner_check.check_observed(url, stub)?
  } else if mode == "stalled" {
    runner_check.check_observed(url, stalled_stub)?
  } else {
    runner_check.check(url)?
  }
  print (json.encode(result.wire)?)
}
"""

type Reply = {status: Int, media: Str, body: Str?}

proc prepare(root: FsRoot) {
  root.write(p"runner-check.xsh", p"deploy/observer/runner-check.xsh".read_text()?)
  for name in ["cycle.xsh", "evidence.xsh", "incident.xsh", "outbox_state.xsh"] { root.write(fp"{name}".require()?, (p"deploy/observer" / name).read_text()?) }
  root.write(p"child.xsh", CHILD)
}

proc reply(status: Int, body: Str? = null, media = "application/json") -> Reply {
  Reply(status:, media:, body:)
}

proc report(sampled: Int, pending = 0, lanes = "{\"pilot\":{\"connected\":true}}", verified = "true", ok = "true", labels = "[\"mac\"]") -> Str {
  let template = r"""{"ok":__OK__,"policy":{"labels":__LABELS__,"lanes":[{"name":"pilot","trusted_refs":["refs/heads/main"],"trusted_repositories":["owner/repo"],"trusted_events":["push"],"trusted_workflows":["build.yml"]}]},"scheduler":{"assigned":{"pilot":0},"active":[],"max_concurrency":2,"sampled_at_ms":__SAMPLED__,"unconfirmed_removals":__PENDING__},"github_session":{"connected":true,"lanes":__LANES__},"vm_execution":{"verified":__VERIFIED__}}"""
  var text = template
  text = text.replace("__OK__", with: ok)
  text = text.replace("__LABELS__", with: labels)
  text = text.replace("__SAMPLED__", with: f"{sampled}")
  text = text.replace("__PENDING__", with: f"{pending}")
  text = text.replace("__LANES__", with: lanes)
  text.replace("__VERIFIED__", with: verified)
}

proc capture(root: FsRoot, mode: Str, fixture_reply: Reply?) -> Result[Str, Error] {
  let dir = root.host_path()?
  if fixture_reply == null {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let url = f"http://127.0.0.1:{port}/operationalz"
    let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", mode, url])
    let child = process.spawn_duplex(command, lifetime: 10s)?
    let connection = listener.accept(timeout: 5s)?
    let _ = connection.recv(4096, timeout: 5s)?
    connection.close()
    listener.close()
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let status = wait child?
    assert status.ok, output as Str
    return Ok(output as Str)
  }
  let response = fixture_reply?
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  let url = f"http://127.0.0.1:{port}/operationalz"
  let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", mode, url])
  let child = process.spawn_duplex(command, lifetime: 10s)?
  let connection = listener.accept(timeout: 5s)?
  let _ = connection.recv(4096, timeout: 5s)?
  let body = response.body ?? ""
  let wire = f"HTTP/1.1 {response.status} OK\r\nContent-Type: {response.media}\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  connection.send(bytes.from_text(wire), timeout: 5s)
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  connection.close()
  listener.close()
  assert status.ok, output as Str
  Ok(output as Str)
}

proc capture_node(mode: Str, fixture_reply: Reply?) -> Result[Str, Error] {
  guard fixture_reply != null else {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let url = f"http://127.0.0.1:{port}/operationalz"
    let command = process.command_argv("node", ["node", "--input-type=module", "-e", NODE_ORACLE, mode, url])
    let child = process.spawn_duplex(command, lifetime: 10s)?
    let connection = listener.accept(timeout: 5s)?
    let _ = connection.recv(4096, timeout: 5s)?
    connection.close()
    listener.close()
    var output = b""
    while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
    let status = wait child?
    assert status.ok, output as Str
    return Ok(output as Str)
  }
  let response = fixture_reply?
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  let url = f"http://127.0.0.1:{port}/operationalz"
  let command = process.command_argv("node", ["node", "--input-type=module", "-e", NODE_ORACLE, mode, url])
  let child = process.spawn_duplex(command, lifetime: 10s)?
  let connection = listener.accept(timeout: 5s)?
  let _ = connection.recv(4096, timeout: 5s)?
  let body = response.body ?? ""
  let wire = f"HTTP/1.1 {response.status} OK\r\nContent-Type: {response.media}\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  connection.send(bytes.from_text(wire), timeout: 5s)
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  connection.close()
  listener.close()
  assert status.ok, output as Str
  Ok(output as Str)
}

proc compare(root: FsRoot, mode: Str, fixture_reply: Reply?) -> Result[Str, Error] {
  let expected = capture_node(mode, fixture_reply)?
  let actual = capture(root, mode, fixture_reply)?
  assert json.encode(json.decode(actual)?)? == json.encode(json.decode(expected)?)?, f"mode {mode}: got {actual}, Node {expected}"
  Ok(actual)
}

test runner_check_matches_node_through_http {
  with root = fs.tempdir_in(p".work/tmp")? {
    prepare(root)
    let now = time.now()
    let healthy = compare(root, "plain", reply(200, report(now)))?
    assert "\"ok\":true" in healthy and "\"verified\":true" in healthy
    let pending = compare(root, "plain", reply(200, report(now, pending: 2)))?
    assert "\"pending\":2" in pending and "\"ok\":false" in pending
    let stale = compare(root, "plain", reply(200, report(now - 31000)))?
    assert stale.trim() == r"""{"ok":false,"reason":"scheduler"}"""
    let lanes = compare(root, "plain", reply(200, report(now, lanes: "{}")))? 
    assert lanes.trim() == r"""{"ok":false,"reason":"lanes"}"""
    for mode in ["plain", "observe"] {
      let empty_lanes = compare(root, mode, reply(200, report(now, lanes: "[]")))?
      assert "\"reason\":\"lanes\"" in empty_lanes
    }
    let unavailable = compare(root, "plain", reply(503, report(now)))?
    assert "\"ok\":false" in unavailable and "\"pending\":0" in unavailable
    let observed = compare(root, "observe", reply(200, report(now)))?
    assert "\"queued\":0" in observed and "\"warming\":false" in observed and "\"ok\":true" in observed
    let stalled = compare(root, "stalled", reply(200, report(now)))?
    assert "\"warming\":false" in stalled and "\"ok\":false" in stalled and "demand unseen" in stalled
    let observed_lanes = compare(root, "observe", reply(200, report(now, lanes: "{}")))? 
    assert "\"disconnected\":[\"pilot\"]" in observed_lanes and "\"reason\":\"lanes\"" in observed_lanes
    let bad_labels = compare(root, "observe", reply(200, report(now, labels: "[]")))?
    assert bad_labels.trim() == r"""{"ok":false,"reason":"controller"}"""
    let plain_labels = compare(root, "plain", reply(200, report(now, labels: "[]")))?
    assert "\"ok\":true" in plain_labels
    let malformed = compare(root, "plain", reply(200, "{"))?
    assert malformed.trim() == r"""{"ok":false,"reason":"controller"}"""
    let wrong_media = compare(root, "plain", reply(200, report(now), media: "text/plain"))?
    assert wrong_media.trim() == r"""{"ok":false,"reason":"controller"}"""
    let padded = report(now)
    let padding = " ".repeat(65537 - padded.byte_len())?
    let oversize = compare(root, "plain", reply(200, padded + padding))?
    assert oversize.trim() == r"""{"ok":false,"reason":"controller"}"""
    let future = compare(root, "plain", reply(200, report(now + 5000)))?
    assert future.trim() == r"""{"ok":false,"reason":"scheduler"}"""
    let controller = compare(root, "plain", null)?
    assert controller.trim() == r"""{"ok":false,"reason":"controller"}"""
  }
}

proc unused_demand(policy: Any, status: Map[Any]) -> Result[Map[Any], Error] {
  let _ = policy
  let _ = status
  Ok({queued: 0, stalled: [], warming: false})
}

test duplicate_keys_fail_closed_unlike_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    prepare(root)
    let body = report(time.now()).replace("\"ok\":true", with: "\"ok\":false,\"ok\":true")
    for mode in ["plain", "observe"] {
      let response = reply(200, body)
      let expected = capture_node(mode, response)?
      let actual = capture(root, mode, response)?
      assert "\"ok\":true" in expected
      assert actual.trim() == r"""{"ok":false,"reason":"controller"}"""
    }
  }
}

test refused_runner_controller_is_reported {
  let listener = net.listen("127.0.0.1", 0)?
  let url = f"http://127.0.0.1:{listener.port}/operationalz"
  listener.close()
  assert runner_check.check(url)?.reason == cycle.Controller
  assert runner_check.check_observed(url, unused_demand)?.reason == cycle.Controller
}
