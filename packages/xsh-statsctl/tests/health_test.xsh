##! Differential health judgments using a synthetic, in-process Node context.
use health

type Fixture = {name: Str, project: Str, analytics: Bool, projects: health.ProjectsRead, deployments: health.DeploymentRead, observe: health.ObserveRead}

const ORACLE = r"""
import { healthCommand } from './cloudflare/src/cli/commands/health.ts';
import { CommandError } from './cloudflare/src/cli/exit.ts';
import { projectEntry, deploymentHistory, observeHealth } from './cloudflare/test/cli/support.ts';
const [name, project] = process.argv.slice(1);
const now = 1700000000000;
let collector = { lastRunAtMs: 1, lastSuccessAtMs: 1, lastError: null, stale: false };
let history = deploymentHistory(project);
let observe = observeHealth(now - 3600000);
let analytics = true, deployments = true;
const failures = {};
if (name === 'mixed') {
  collector = { lastRunAtMs: null, lastSuccessAtMs: null, lastError: 'quota', stale: true };
  failures.deployments = [4, 'http_503', 'fixture deployment unavailable'];
  observe = observeHealth(now - 3600001, { cleanupBacklog: 2, cleanupLagMs: 3630000, evicted: 3, issueCapacity: 7 });
}
if (name === 'never') {
  history = deploymentHistory(project, { sync: null });
  observe = observeHealth(now, { newestAtMs: null });
}
if (name === 'sync') history = deploymentHistory(project, { sync: { lastAttemptAtMs: 2, lastSuccessAtMs: null, error: 'api', truncated: true } });
if (name === 'disabled') history = deploymentHistory(project, { enabled: false, sync: null });
if (name === 'expanded-year') collector = { lastRunAtMs: 1, lastSuccessAtMs: 253402300800000, lastError: null, stale: true };
if (name === 'boundary') observe = observeHealth(now - 3600000, { cleanupBacklog: 1, cleanupLagMs: 3600000 });
if (name === 'large') observe = observeHealth(now - 3600001, { cleanupBacklog: 1, cleanupLagMs: 9007199254710000 });
if (name === 'unsupported') { analytics = false; deployments = false; }
if (name === 'allfailed') { failures.projects = [4, 'project_error', 'project read failed']; failures.deployments = [4, 'deployment_error', 'deployment read failed']; failures.observe = [4, 'observe_error', 'observe read failed']; }
if (name === 'auth') { failures.projects = [4, 'project_error', 'project read failed']; failures.deployments = [3, 'auth', 'authentication failed']; }
if (name === 'missing') delete collector.lastSuccessAtMs;
const values = { projects: [projectEntry(project, { collector })], deployments: history, observe };
const context = {
  origin: 'fixture://no-network', target: 'orange', signal: new AbortController().signal, now: () => now,
  option: key => key === 'project' ? project : undefined, flag: () => false,
  http: { async getJson(path, decode) {
    if (path === '/api/v1/capabilities') return { kind: 'ok', value: decode({ projectSource: 'cloudflare', analyticsCollection: analytics, cloudflareDeployments: deployments, tailEvents: true, applicationEvents: true }) };
    const key = path === '/api/v1/projects' ? 'projects' : path.endsWith('/deployments') ? 'deployments' : path === '/api/observe/stats/health' ? 'observe' : null;
    if (key === null) throw new Error('unexpected fixture path');
    if (name === 'interrupted' && key === 'projects') throw new DOMException('interrupted', 'AbortError');
    if (failures[key]) throw new CommandError(...failures[key]);
    return { kind: 'ok', value: decode(values[key]) };
  }}
};
try {
  const {result} = await healthCommand.execute(context);
  const section = value => ({state: value.state, reasons: value.reasons});
  console.log(JSON.stringify({collector: section(result.payload.collector), deployments: section(result.payload.deployments), observe: section(result.payload.observe), warnings: result.warnings}));
} catch (error) {
  if (!(error instanceof CommandError)) { console.log(JSON.stringify({unexpected: error.name === (name === 'interrupted' ? 'AbortError' : 'Error')})); process.exit(0); }
  console.log(JSON.stringify({failed: {code: error.code, message: error.message, kind: error.exit === 3 ? 'auth' : 'other'}}));
}
"""

pure failure(kind: health.FailureKind, code: Str, message: Str) -> health.Failure { {kind, code, message} }
pure fixture(name: Str, project = "stats") -> Fixture {
  var collector = health.Collector(lastRunAtMs: 1, lastSuccessAtMs: 1, lastError: null, stale: false)
  var deployment = health.Deployment(true, 0, {lastAttemptAtMs: 1700000000000, lastSuccessAtMs: 1700000000000, error: null, truncated: false})
  var observe = health.Observe(newestAtMs: 1699996400000, cleanupBacklog: 0, cleanupLagMs: 0, evicted: 0, issueCapacity: 500)
  var projects_failure: health.Failure? = null
  var deployment_failure: health.Failure? = null
  var observe_failure: health.Failure? = null
  var analytics = true
  var supported = true
  if name == "mixed" {
    collector = {lastRunAtMs: null, lastSuccessAtMs: null, lastError: "quota", stale: true}
    deployment_failure = failure(.Other, "http_503", "fixture deployment unavailable")
    observe = {newestAtMs: 1699996399999, cleanupBacklog: 2, cleanupLagMs: 3630000, evicted: 3, issueCapacity: 7}
  }
  if name == "never" { deployment = {...deployment, sync: null}; observe = {...observe, newestAtMs: null} }
  if name == "sync" { deployment = {...deployment, sync: {lastAttemptAtMs: 2, lastSuccessAtMs: null, error: "api", truncated: true}} }
  if name == "disabled" { deployment = {...deployment, enabled: false, sync: null} }
  if name == "expanded-year" { collector = {...collector, lastSuccessAtMs: 253402300800000, stale: true} }
  if name == "boundary" { observe = {...observe, cleanupBacklog: 1, cleanupLagMs: 3600000} }
  if name == "large" { observe = {...observe, newestAtMs: 1699996399999, cleanupBacklog: 1, cleanupLagMs: 9007199254710000} }
  if name == "unsupported" { analytics = false; supported = false }
  if name == "allfailed" {
    projects_failure = failure(.Other, "project_error", "project read failed")
    deployment_failure = failure(.Other, "deployment_error", "deployment read failed")
    observe_failure = failure(.Other, "observe_error", "observe read failed")
  }
  if name == "auth" { projects_failure = failure(.Other, "project_error", "project read failed"); deployment_failure = failure(.Auth, "auth", "authentication failed") }
  let projects: health.ProjectsRead = if let error = projects_failure { .ProjectsFailure(error) } else { .Projects([{id: project, collector}]) }
  let deployments: health.DeploymentRead = if !supported { .DeploymentUnsupported } else if let error = deployment_failure { .DeploymentFailure(error) } else { .DeploymentData(deployment) }
  let observed: health.ObserveRead = if project != "stats" { .NotObserved } else if let error = observe_failure { .ObserveFailure(error) } else { .ObserveData(observe) }
  {name, project, analytics, projects, deployments, observe: observed}
}

pure section(value: health.Section) -> Map[Any] { {state: f"{value.state}", reasons: [health.reason_json(reason) for reason in value.reasons]} }
proc native(item: Fixture) -> Result[Map[Any], Error] {
  let result = health.assess(item.project, item.analytics, item.projects, item.deployments, item.observe, 1700000000000)?
  match result {
    health.Assessed(value) => Ok({collector: section(value.collector), deployments: section(value.deployments), observe: section(value.observe), warnings: [{code: warning.code, message: warning.message} for warning in value.warnings]})
    health.Failed(error) => Ok({failed: {code: error.code, message: error.message, kind: if error.kind is .Auth { "auth" } else { "other" }}})
    else => { fail "unexpected native result" }
  }
}

proc oracle(item: Fixture) -> Result[Map[Any], Error] {
  let node = process.which("node")?
  let scratch = f"{fs.cwd()?}/../../.work/tmp"
  let command = process.command_argv(node, ["node", "--experimental-strip-types", "--input-type=module", "-e", ORACLE, item.name, item.project], cwd: p"../..", env_clear: true, env: {HOME: scratch, TMPDIR: scratch, NO_COLOR: "1"})
  let child = process.spawn_duplex(command, lifetime: 15s)?
  var out = b""
  while let part = child.read_stdout(65536, timeout: 10s)? { out = bytes.concat([out, part]) }
  var err = b""
  while let part = child.read_stderr(65536, timeout: 10s)? { err = bytes.concat([err, part]) }
  let status = wait child?
  assert status.exited_with(0), err as Str
  json.decode(out as Str)?.require()
}

test assessed_sections_match_real_node_command_without_network {
  for name in ["healthy", "mixed", "never", "sync", "disabled", "expanded-year", "boundary", "large", "unsupported", "allfailed", "auth"] {
    let item = fixture(name)
    let ours = json.encode(native(item)?)?
    let theirs = json.encode(oracle(item)?)?
    assert ours == theirs, f"{name}: XSH {ours}; Node {theirs}"
  }
  let item = fixture("healthy", project: "other")
  assert json.encode(native(item)?)? == json.encode(oracle(item)?)?
}

test node_propagates_missing_required_field_and_interruption {
  for name in ["missing", "interrupted"] {
    let result = oracle(fixture(name))?
    assert result.get("unexpected")?.require(Bool)?
  }
}

test invalid_capture_and_unknown_project_are_distinct {
  let item = fixture("healthy")
  assert health.assess("stats", true, item.projects, item.deployments, .NotObserved, 1700000000000)? is .InvalidCapture
  let unknown: health.ProjectsRead = .Projects([])
  assert health.assess("stats", true, unknown, item.deployments, item.observe, 1700000000000)? is .UnknownProject(_)
}
