##! Replay outside-watch scenarios from the recorded fixture and print observed results.
use outside_watch

var fixture_bodies: Map[Str] = {}
var scenario_down: List[Str] = []
var scenario_fail_host = ""
var scenario_fail_status = 0
var scenario_wrong_host = ""
var scenario_wrong_body = ""
var scenario_replica = false
var scenario_timeout_host = ""
var scenario_open: Int? = null
var scenario_seen: Map[Int] = {}
var scenario_calls: List[Str] = []
var scenario_title = ""
var scenario_body = ""

proc fake_get(item: outside_watch.Target) -> Result[outside_watch.Fetched, Error] {
  let host = item.name
  let attempt = (scenario_seen.get(host) ?? 0) + 1
  scenario_seen = scenario_seen.set(host, attempt)
  if host in scenario_down {
    return Ok(outside_watch.Fetched(status: 503, headers: [], body: b""))
  }
  if host == scenario_fail_host and attempt == 1 {
    return Ok(outside_watch.Fetched(status: scenario_fail_status, headers: [], body: b""))
  }
  if host == scenario_timeout_host and attempt == 1 {
    return Err(outside_watch.OutsideError.Fetch(message: "TimeoutError"))
  }
  if host == scenario_wrong_host {
    return Ok(outside_watch.Fetched(status: 200, headers: [], body: bytes.from_text(scenario_wrong_body)))
  }
  var headers: List[outside_watch.Header] = []
  if scenario_replica {
    headers += [outside_watch.Header(name: "x-stuff-served-by", value: "replica")]
  }
  let body = fixture_bodies.get(host) ?? ""
  Ok(outside_watch.Fetched(status: 200, headers:, body: bytes.from_text(body)))
}

proc fake_list() -> Result[Int?, Error] {
  Ok(scenario_open)
}

proc fake_create(title: Str, body: Str, labels: List[Str]) -> Result[Int, Error] {
  scenario_calls += ["create"]
  scenario_title = title
  scenario_body = body
  Ok(9)
}

proc fake_comment(number: Int, body: Str) -> Result[Unit, Error] {
  scenario_calls += ["comment"]
  Ok(())
}

proc fake_close(number: Int) -> Result[Unit, Error] {
  scenario_calls += ["closed"]
  Ok(())
}

let fixture = json.read(Path(args[0]))?.require(Map[Any])?
let bodies = fixture.get("bodies")?.require(Map[Any])?
for {key, value} in bodies {
  fixture_bodies = fixture_bodies.set(key, value.require(Str)?)
}
let scenarios = fixture.get("scenarios")?.require(List[Any])?
var observed: List[Any] = []
for scenario_value in scenarios {
  let scenario = scenario_value.require(Map[Any])?
  let input = scenario.get("input")?.require(Map[Any])?

  scenario_down = []
  scenario_fail_host = ""
  scenario_fail_status = 0
  scenario_wrong_host = ""
  scenario_wrong_body = ""
  scenario_replica = false
  scenario_timeout_host = ""
  scenario_open = null
  scenario_seen = {}
  scenario_calls = []
  scenario_title = ""
  scenario_body = ""

  let open_value = input.get("open") ?? null
  if open_value is Int { scenario_open = open_value.require(Int) ?? null }
  if "down" in input {
    let down = input.get("down") ?? null
    if down is List[Any] {
      for item in down.require(List[Any])? { scenario_down += [item.require(Str)?] }
    }
  }
  if "failOnce" in input {
    let fail = input.get("failOnce")?.require(Map[Any])?
    scenario_fail_host = fail.get("host")?.require(Str)?
    scenario_fail_status = fail.get("status")?.require(Int)?
  }
  if "wrong" in input {
    let wrong = input.get("wrong")?.require(Map[Any])?
    scenario_wrong_host = wrong.get("host")?.require(Str)?
    scenario_wrong_body = wrong.get("body")?.require(Str)?
  }
  if "replica" in input {
    scenario_replica = input.get("replica")?.require(Bool)?
  }
  if "timeoutOnce" in input {
    scenario_timeout_host = input.get("timeoutOnce")?.require(Str)?
  }

  let outcome = outside_watch.watch(
    outside_watch.targets(),
    fake_get,
    fake_list,
    fake_create,
    fake_comment,
    fake_close,
    "run",
    attempts: 3,
    pause_ms: 0,
  )?
  observed += [{
    calls: scenario_calls,
    failed: outcome.failed,
    title: scenario_title,
    body: scenario_body,
    seen: scenario_seen,
    info: outcome.info,
    failure_message: outcome.failure,
  }]
}
print (json.encode(observed)?)
