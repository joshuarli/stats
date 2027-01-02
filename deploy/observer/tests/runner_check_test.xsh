use runner-check as runner_check
use runners

# Expected results were recorded once from observer.mjs runnerCheck under Node
# 26.13.1 at revision c7a90118 before the reference implementation was deleted.
const CHILD = r"""
use runner-check as runner_check

cli main(mode: Str, url: Str) {
  if mode == "probe" {
    let probed = runner_check.probe_observed(url)?
    print (json.encode({check: probed.check.wire, policy: probed.policy, assigned: probed.assigned})?)
  } else {
    let result = runner_check.check(url)?
    print (json.encode(result.wire)?)
  }
}
"""

type Reply = {status: Int, media: Str, body: Str?}

proc prepare(root: FsRoot) {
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
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  let url = f"http://127.0.0.1:{port}/operationalz"
  if fixture_reply != null {
    let response = fixture_reply?
    let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", mode, url], env: {XSH_MODULE_PATH: "deploy/observer"})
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
    return Ok(output as Str)
  }
  let command = process.command_argv("xsh", ["xsh", dir / "child.xsh", "--", mode, url], env: {XSH_MODULE_PATH: "deploy/observer"})
  let child = process.spawn_duplex(command, lifetime: 10s)?
  let connection = listener.accept(timeout: 5s)?
  let _ = connection.recv(4096, timeout: 5s)?
  connection.close()
  listener.close()
  var output = b""
  while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
  let status = wait child?
  assert status.ok, output as Str
  Ok(output as Str)
}

proc fixture_value(fixture: Map[Any], key: Str) -> Result[Any, Error] {
  let value = (fixture.get(key) ?? null).require(Any?) ?? null
  guard value != null else { fail f"missing fixture {key}" }
  Ok(value)
}

pure strip_demand(fields: Map[Any]) -> Map[Any] {
  var result: Map[Any] = {}
  for {key, value} in fields {
    if key in ["queued", "stalled", "warming"] { continue }
    result[key] = value
  }
  result
}

proc verify_plain(root: FsRoot, fixture: Map[Any], fixture_reply: Reply?, key: Str) -> Result[Str, Error] {
  let actual = capture(root, "plain", fixture_reply)?
  let expected = fixture_value(fixture, key)?
  assert json.decode(actual)? == expected, f"case {key}: got {actual}"
  Ok(actual)
}

proc probe_output(root: FsRoot, fixture_reply: Reply?) -> Result[Map[Any], Error] {
  let actual = capture(root, "probe", fixture_reply)?
  let fields = json.decode(actual)?.require(Map[Any])?
  Ok(fields)
}

test runner_check_matches_recorded_reference_through_http {
  with root = fs.tempdir_in(p".work/tmp")? {
    prepare(root)
    let fixture = json.read(p"deploy/observer/tests/fixtures/runner_check.json")?.require(Map[Any])?
    let healthy = verify_plain(root, fixture, reply(200, report(time.now())), "healthy")?
    assert "\"ok\":true" in healthy and "\"verified\":true" in healthy
    let pending = verify_plain(root, fixture, reply(200, report(time.now(), pending: 2)), "pending")?
    assert "\"pending\":2" in pending and "\"ok\":false" in pending
    let stale = verify_plain(root, fixture, reply(200, report(time.now() - 31000)), "stale")?
    assert stale.trim() == r"""{"ok":false,"reason":"scheduler"}"""
    let lanes = verify_plain(root, fixture, reply(200, report(time.now(), lanes: "{}")), "lanes")?
    assert lanes.trim() == r"""{"ok":false,"reason":"lanes"}"""
    let empty_lanes = verify_plain(root, fixture, reply(200, report(time.now(), lanes: "[]")), "empty_lanes_plain")?
    assert "\"reason\":\"lanes\"" in empty_lanes
    let empty_lanes_probe = probe_output(root, reply(200, report(time.now(), lanes: "[]")))?
    assert empty_lanes_probe.get("check")?.require(Map[Any])? == strip_demand(fixture_value(fixture, "empty_lanes_observe")?.require(Map[Any])?)
    let unavailable = verify_plain(root, fixture, reply(503, report(time.now())), "unavailable")?
    assert "\"ok\":false" in unavailable and "\"pending\":0" in unavailable
    let observed_probe = probe_output(root, reply(200, report(time.now())))?
    let observed_check = observed_probe.get("check")?.require(Map[Any])?
    let observed_expected = fixture_value(fixture, "observed")?.require(Map[Any])?
    assert observed_check == strip_demand(observed_expected)
    assert (observed_probe.get("policy") ?? null) != null
    let observed_lanes = probe_output(root, reply(200, report(time.now(), lanes: "{}")))?
    assert observed_lanes.get("check")?.require(Map[Any])? == strip_demand(fixture_value(fixture, "observed_lanes")?.require(Map[Any])?)
    let bad_labels = probe_output(root, reply(200, report(time.now(), labels: "[]")))?
    assert bad_labels.get("check")?.require(Map[Any])? == fixture_value(fixture, "bad_labels")?.require(Map[Any])?
    let plain_labels = verify_plain(root, fixture, reply(200, report(time.now(), labels: "[]")), "plain_labels")?
    assert "\"ok\":true" in plain_labels
    let malformed = verify_plain(root, fixture, reply(200, "{"), "malformed")?
    assert malformed.trim() == r"""{"ok":false,"reason":"controller"}"""
    let wrong_media = verify_plain(root, fixture, reply(200, report(time.now()), media: "text/plain"), "wrong_media")?
    assert wrong_media.trim() == r"""{"ok":false,"reason":"controller"}"""
    let padded = report(time.now())
    let padding = " ".repeat(65537 - padded.byte_len())?
    let oversize = verify_plain(root, fixture, reply(200, padded + padding), "oversize")?
    assert oversize.trim() == r"""{"ok":false,"reason":"controller"}"""
    let future = verify_plain(root, fixture, reply(200, report(time.now() + 600000)), "future")?
    assert future.trim() == r"""{"ok":false,"reason":"scheduler"}"""
    let controller = verify_plain(root, fixture, null, "controller")?
    assert controller.trim() == r"""{"ok":false,"reason":"controller"}"""

    let lanes_value = [runners.LaneSpec(key: "pilot", lane: {}, labels: ["mac"], name: "pilot")]
    let states = [runners.ScanStatus(key: "pilot", lane_name: "pilot", next_ms: 0, has_result: true, jobs: [], expires_ms: 1000)]
    var status = observed_check
    status = status.set("assigned", observed_probe.get("assigned") ?? null)
    let demand = runners.queue_snapshot(true, status, 0, lanes_value, states, {})?
    assert demand.sample.get("queued")?.require(Int)? == observed_expected.get("queued")?.require(Int)?
    assert demand.sample.get("warming")?.require(Bool)? == observed_expected.get("warming")?.require(Bool)?
    assert json.encode(demand.sample.get("stalled")?)? == json.encode(observed_expected.get("stalled")?)?

    let stalled_expected = fixture_value(fixture, "stalled")?.require(Map[Any])?
    let job_one: Map[Any] = {id: 1, lane: "pilot", created: "2020-01-01T00:00:00Z"}
    let job_two: Map[Any] = {id: 2, lane: "pilot", created: "2020-01-01T00:00:00Z"}
    let stalled_states = [runners.ScanStatus(key: "pilot", lane_name: "pilot", next_ms: 0, has_result: true, jobs: [job_one, job_two], expires_ms: 100000)]
    let free_status = observed_check.set("assigned", observed_probe.get("assigned") ?? null)
    let stalled = runners.queue_snapshot(true, free_status, 61000, lanes_value, stalled_states, {"1": 1})?
    assert stalled.sample.get("queued")?.require(Int)? == stalled_expected.get("queued")?.require(Int)?
    assert stalled.sample.get("warming")?.require(Bool)? == stalled_expected.get("warming")?.require(Bool)?
    let stalled_rows = stalled.sample.get("stalled")?.require(List[Map[Any]])?
    assert stalled_rows.len() == 1
    assert stalled_rows[0].get("lane")?.require(Str)? == "pilot"
    assert stalled_rows[0].get("reason")?.require(Str)? == "demand unseen"
  }
}

test duplicate_keys_fail_closed_unlike_reference {
  with root = fs.tempdir_in(p".work/tmp")? {
    prepare(root)
    let fixture = json.read(p"deploy/observer/tests/fixtures/runner_check.json")?.require(Map[Any])?
    let body = report(time.now()).replace("\"ok\":true", with: "\"ok\":false,\"ok\":true")
    for mode in ["plain", "probe"] {
      let response = reply(200, body)
      let key = if mode == "plain" { "duplicate_plain" } else { "duplicate_observe" }
      let expected = fixture_value(fixture, key)?.require(Map[Any])?
      assert expected.get("ok")?.require(Bool)? == true
      let actual = capture(root, mode, response)?
      if mode == "plain" {
        assert actual.trim() == r"""{"ok":false,"reason":"controller"}"""
      } else {
        let fields = json.decode(actual)?.require(Map[Any])?
        assert fields.get("check")?.require(Map[Any])? == json.decode(r"""{"ok":false,"reason":"controller"}""")?.require(Map[Any])?
      }
    }
  }
}

test refused_runner_controller_is_reported {
  let listener = net.listen("127.0.0.1", 0)?
  let url = f"http://127.0.0.1:{listener.port}/operationalz"
  listener.close()
  assert runner_check.check(url)?.reason == runner_check.Controller
  assert runner_check.probe_observed(url)?.check.reason == runner_check.Controller
}
