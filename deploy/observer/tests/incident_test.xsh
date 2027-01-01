# Real incumbent, with an in-memory synthetic statsctl bundle; no network or tokens.
const ORACLE = r"""
import {readFileSync, writeFileSync} from 'node:fs';
import {resolve} from 'node:path';
const dir = process.argv[1];
const inputs = JSON.parse(readFileSync(resolve(dir, 'inputs.json'), 'utf8'));
writeFileSync(resolve(dir, 'statsctl.mjs'), 'export async function main(a, {io}) { io.stdout(JSON.stringify(globalThis.__fixture)); return 7; }');
process.argv[1] = './deploy/observer/runner-health.xsh';
const {incidentCheck, recordIncident, parseServices} = await import('./deploy/observer/observer.mjs');
const observations = [], calls = [], emitted = [], open = new Set();
for (const value of inputs) {
  globalThis.__fixture = value;
  const result = await incidentCheck(resolve(dir, 'statsctl'), 'stuff');
  observations.push(result);
  recordIncident({transition(condition, failed) {
    calls.push({condition, failed});
    if (open.has(condition) !== failed) { emitted.push({condition, failed}); if (failed) open.add(condition); else open.delete(condition); }
  }}, 'stuff', result.state);
}
const serviceInputs = [undefined, 'a', 'stuff,tansu', '', 'a,a', 'A', 'a-', 'a\n', 'a'.repeat(32), 'a'.repeat(33), 'a,,b'];
const services = serviceInputs.map(v => { try { return {ok:true, names:parseServices(v)}; } catch { return {ok:false, names:[]}; } });
console.log(JSON.stringify({observations,calls,emitted,services}));
"""

# A subprocess is used only by this test to load the module alongside the fixture.
const CHILD = r"""
use incident
type ServiceResult = {ok: Bool, names: List[Str]}
cli main(file: Path) {
  let inputs = json.decode(file.read_text()?)?.require(List[Any])?
  var observations: List[Map[Any]] = []
  var calls: List[incident.Transition] = []
  var emitted: List[incident.Transition] = []
  var open: Set[Str] = set.empty()
  for value in inputs {
    let result = incident.interpret(value.require(Any?)?)?
    observations += [result.wire]
    for change in incident.transitions("stuff", result.state) {
      calls += [change]
      if (change.condition in open) != change.failed {
        emitted += [change]
        if change.failed { open = open.add(change.condition) } else { open = open.remove(change.condition) }
      }
    }
  }
  let service_inputs: List[Str?] = [null, "a", "stuff,tansu", "", "a,a", "A", "a-", "a\n", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "a,,b"]
  var services: List[ServiceResult] = []
  for value in service_inputs {
    match incident.parse_services(value) {
      Ok(names) => { services += [ServiceResult(ok: true, names:)] }
      Err(_) => { services += [ServiceResult(ok: false, names: [])] }
    }
  }
  print (json.encode({observations, calls, emitted, services})?)
}
"""
const TRANSITION_ORACLE = r"""
process.argv[1] = './deploy/observer/runner-health.xsh';
const {recordIncident} = await import('./deploy/observer/observer.mjs');
const attempted = [];
try { recordIncident({transition(condition, failed) {
  attempted.push({condition, failed});
  if (attempted.length === 2) throw Error('synthetic-secret');
}}, 'stuff', 'cancelling'); } catch {}
console.log(JSON.stringify(attempted));
"""
const TRANSITION_CHILD = r"""
use incident
var attempted: List[incident.Transition] = []
proc write(change: incident.Transition) {
  attempted += [change]
  fail "synthetic write failure" when attempted.len() == 2
}
proc apply(changes: List[incident.Transition]) {
  for change in changes { write(change)? }
}
let result = apply(incident.transitions("stuff", .StateCancelling))
assert result is Err(_)
print (json.encode(attempted)?)
"""

const FAILURE_ORACLE = r"""
import {writeFileSync} from 'node:fs';
import {resolve} from 'node:path';
const dir = process.argv[1];
writeFileSync(resolve(dir, 'statsctl.mjs'), `export async function main(a, {io}) {
  switch (globalThis.__failure) {
    case 'throw': throw new Error('synthetic-secret');
    case 'hang': return new Promise(() => {});
    case 'oversize': io.stdout('x'.repeat(65537)); return 0;
    case 'unreadable': io.stdout('{'); return 0;
  }
}`);
process.argv[1] = './deploy/observer/runner-health.xsh';
const {incidentCheck} = await import('./deploy/observer/observer.mjs');
const out = [];
for (const mode of ['throw', 'hang', 'oversize', 'unreadable']) {
  globalThis.__failure = mode;
  out.push(await incidentCheck(resolve(dir, 'statsctl'), 'stuff', 10));
}
console.log(JSON.stringify(out));
"""

const COMPARE = r"""
import {readFileSync} from 'node:fs';
import {isDeepStrictEqual} from 'node:util';
const a = JSON.parse(readFileSync(process.argv[1], 'utf8'));
const b = JSON.parse(readFileSync(process.argv[2], 'utf8'));
if (!isDeepStrictEqual(a, b)) { console.error('parity mismatch'); process.exit(1); }
"""

proc prepare(root: FsRoot) {
  let _ = module.load(p"deploy/observer/incident.xsh")?
  root.write(p"incident.xsh", p"deploy/observer/incident.xsh".read_text()?)
  root.write(p"child.xsh", CHILD)
}

test incident_differential_offline {
  let root = fs.tempdir_in(p".work/tmp")?
  prepare(root)
  let fixtures = r"""[
    {"secret":"synthetic-secret","payload":{"secret":"synthetic-secret","incident":{"state":"ok","secret":"synthetic-secret"}}},
    {"payload":{"incident":{"state":"incident","reason":"synthetic","operations":[{"operation":"one","state":"failing","current":{"events":2,"share":0.5}},{"operation":"two","state":"clear"},{"operation":"three","state":"cancelling"}],"producers":{"silent":[{"id":"s1","silentMs":12}]},"coverage":{"state":"insufficient","reason":"synthetic","expected":2,"basis":"declared","missing":{"count":1,"producers":[]}}}}},
    {"payload":{"incident":{"state":"incident","reason":null,"operations":null,"coverage":null,"producers":{"silent":null}}}},
    {"payload":{"incident":{"state":"unknown"}}},
    {}, null, false, [], {"payload":null}, {"payload":{"incident":false}}, {"payload":{"incident":{"state":"future"}}}, {"payload":{"incident":{"state":17}}},
    {"payload":{"incident":{"state":"incident","reason":"present","operations":[{"operation":"full","state":"failing","reason":"diagnostic","source":"frames","current":{"events":4,"failed":2,"cancelled":0,"share":0.5,"cancelledShare":0.0,"fromMs":1,"toMs":2},"baseline":null,"threshold":0.25,"sinceOnset":null,"cancellationRise":false,"cancellationBaseline":null,"cancellationThreshold":null}],"producers":{"silent":[{"id":"sample","startedAtMs":1,"lastReportedMs":2,"silentMs":3}]},"coverage":{"state":"sufficient","reason":"sample","fromMs":1,"toMs":2,"expected":null,"basis":null,"reported":1,"unframed":0,"missing":{"count":0,"unidentified":0,"producers":[]}}}}},
    {"payload":{"incident":{"state":"silent"}}},
    {"payload":{"incident":{"state":"insufficient-coverage"}}},
    {"payload":{"incident":{"state":"cancelling"}}},
    {"payload":{"incident":{"state":"incident"}}},
    {"payload":{"incident":{"state":"stopped"}}},
    {"payload":{"incident":{"state":"cancelling"}}},
    {"payload":{"incident":{"state":"idle"}}},
    {"payload":{"incident":{"state":"ok"}}}
  ]"""
  root.write(p"inputs.json", fixtures)
  let dir = root.host_path()?
  let input = dir / "inputs.json"
  let oracle = run.capture --text --timeout=10s node --input-type=module -e $ORACLE $dir
  assert oracle.status.ok
  let actual = run.capture --text --timeout=10s xsh (dir / "child.xsh") -- $input
  assert actual.status.ok, actual.stderr
  assert "synthetic-secret" not in actual.stdout and "synthetic-secret" not in actual.stderr
  root.write(p"oracle.json", oracle.stdout)
  root.write(p"actual.json", actual.stdout)
  let compared = run.capture --text --timeout=5s node --input-type=module -e $COMPARE (dir / "oracle.json") (dir / "actual.json")
  assert compared.status.ok
  # A broken suppression decision must be detected by the same oracle.
  let original = p"deploy/observer/incident.xsh".read_text()?
  assert "state == .StateUnknown" in original
  root.write(p"incident.xsh", original.replace("state == .StateUnknown", with: "state == .Healthy"))
  let mutant = run.capture --text --timeout=10s xsh (dir / "child.xsh") -- $input
  assert mutant.status.ok
  root.write(p"mutant.json", mutant.stdout)
  let mismatch = run.capture --text --timeout=5s node --input-type=module -e $COMPARE (dir / "oracle.json") (dir / "mutant.json")
  assert !mismatch.status.ok
}

test incident_rejects_unsafe_diagnostics_before_output {
  let root = fs.tempdir_in(p".work/tmp")?
  prepare(root)
  let dir = root.host_path()?
  for input in [
    r"""[{"payload":{"incident":{"state":"incident","operations":[{"state":"failing","secret":"synthetic-secret"}]}}}]""",
    r"""[{"payload":{"incident":{"state":"incident","operations":[{"state":"failing","current":{"events":{"secret":"synthetic-secret"}}}]}}}]""",
    r"""[{"payload":{"incident":{"state":"incident","producers":{"silent":[{"id":"x","secret":"synthetic-secret"}]}}}}]""",
    r"""[{"payload":{"incident":{"state":"incident","coverage":{"missing":{"secret":"synthetic-secret"}}}}}]""",
    r"""[{"payload":{"incident":{"state":"incident","operations":{}}}}]""",
    r"""[{"payload":{"incident":{"state":"incident","coverage":{"reported":9007199254740992}}}}]"""
  ] {
    root.write(p"inputs.json", input)
    let result = run.capture --text --timeout=5s xsh (dir / "child.xsh") -- (dir / "inputs.json")
    assert !result.status.ok
    assert "InvalidDiagnostics" in result.stderr
    assert result.stdout == ""
    assert "synthetic-secret" not in result.stderr
  }
}

test transport_failures_leave_incidents_unchanged {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let result = run.capture --text --timeout=5s node --input-type=module -e $FAILURE_ORACLE $dir
  assert result.status.ok
  assert "synthetic-secret" not in result.stdout and "synthetic-secret" not in result.stderr
  assert json.decode(result.stdout)? == json.decode(r"""[{"state":null},{"state":null},{"state":null},{"state":null}]""")?
  prepare(root)
  root.write(p"inputs.json", "[null,null,null,null]")
  let replay = run.capture --text --timeout=5s xsh (dir / "child.xsh") -- (dir / "inputs.json")
  assert replay.status.ok
  let fields = json.decode(replay.stdout)?.require(Map[Any])?
  assert fields.get("calls")?.require(List[Any])?.len() == 0
  assert fields.get("emitted")?.require(List[Any])?.len() == 0
}

test ordered_transition_failure_stops_application {
  let root = fs.tempdir_in(p".work/tmp")?
  prepare(root)
  root.write(p"failure.xsh", TRANSITION_CHILD)
  let dir = root.host_path()?
  let expected = run.capture --text --timeout=5s node --input-type=module -e $TRANSITION_ORACLE
  let actual = run.capture --text --timeout=5s xsh (dir / "failure.xsh")
  assert expected.status.ok and actual.status.ok
  assert "synthetic-secret" not in expected.stdout and "synthetic-secret" not in expected.stderr
  assert "synthetic-secret" not in actual.stdout and "synthetic-secret" not in actual.stderr
  assert json.decode(expected.stdout)? == json.decode(actual.stdout)?
}
