# Expected results were recorded once from runners.mjs queuedJobs under Node 26.13.1
# at revision c7a90118. No Node runs here.
use runners

const RUNS = "runs?status=queued&branch=feature%2Ftest&per_page=100"
const PROGRESS = "runs?status=in_progress&branch=feature%2Ftest&per_page=100"
const JOBS = "runs/8/jobs?per_page=100"
type Lane = {name: Str, trusted_repositories: List[Str], trusted_workflows: List[Str], trusted_refs: List[Str], trusted_events: List[Str]}
type Run = {id: Int, path: Str, event: Str, head_branch: Str}
type Job = {id: Int, status: Str, labels: List[Str], created_at: Str}
type Page = {repo: Str, path: Str, result: Any}
type Scenario = {lane: Lane, pages: List[Page]}
type Pending = {lane: Str, id: Int, created: Str}
type Reference = {ok: Bool, jobs: List[Pending]}

pure run_value(id: Int, event = "push", path = "build.yml", branch = "feature/test") -> Run {
  Run(id:, path:, event:, head_branch: branch)
}
pure job_value(id: Int, status = "queued", labels = ["mac", "arm"], created = "2020-01-01T00:00:00Z") -> Job {
  Job(id:, status:, labels:, created_at: created)
}
pure run_page(path: Str, rows: List[Run], total: Int) -> Result[Page, Error] {
  let result = {total_count: total, workflow_runs: rows}
  Ok(Page(repo: "owner/pilot", path:, result:))
}
pure job_page(path: Str, rows: List[Job], total: Int) -> Result[Page, Error] {
  let result = {total_count: total, jobs: rows}
  Ok(Page(repo: "owner/pilot", path:, result:))
}

proc page_reader(state: runners.ActionsState, repo: Str, path: Str, timeout: Duration) [fs, net, process, time, error] -> Result[runners.ActionRead, Error] {
  let _ = timeout
  let config = state.config.require(Map[Any])?
  let raw_pages = (config.get("pages") ?? null).require(List[Page])?
  let matches = [item for item in raw_pages if item.repo == repo and item.path == path]
  guard matches.len() == 1 else { fail "missing or duplicate page" }
  Ok(runners.ActionRead(state: state, value: matches[0].result))
}

proc verify(scenario: Scenario, expected: Reference, strict_utc = false) -> Result[Unit, Error] {
  let lane = json.decode(json.encode(scenario.lane)?)?.require(Map[Any])?
  let config: Map[Any] = {pages: scenario.pages}
  let initial = runners.actions_new(config, base: "http://stub.invalid")
  let outcome = runners.queued_jobs(lane, ["mac", "arm"], initial, page_reader)
  if strict_utc {
    assert expected.ok and expected.jobs.len() == 1
    match outcome {
      Ok(_) => { fail "non-UTC job date was accepted" },
      Err(_) => (),
    }
  } else if expected.ok {
    let value = outcome?
    assert json.decode(json.encode(value.jobs)?)? == json.decode(json.encode(expected.jobs)?)?
  } else {
    match outcome {
      Ok(_) => { fail "invalid pages were accepted" },
      Err(_) => (),
    }
  }
  Ok(())
}

test offline_queue_matches_reference [fs, process, time, net, error] {
  let lane = Lane(name: "pilot", trusted_repositories: ["owner/pilot"], trusted_workflows: ["build.yml"], trusted_refs: ["refs/heads/feature/test"], trusted_events: ["push"])
  let default_run = run_value(8)
  let default_job = job_value(21)
  let empty = run_page(PROGRESS, [], 0)?
  let one = run_page(RUNS, [default_run], 1)?
  let jobs = job_page(JOBS, [default_job], 1)?
  let hundreds = [run_value(i + 100, event: "other") for i in range(100)]
  let hundred_jobs = [job_value(i + 100, status: "completed") for i in range(100)]
  var cases: List[Scenario] = [
    Scenario(lane:, pages: [one, jobs, empty]),
    Scenario(lane:, pages: [run_page(RUNS, [default_run, run_value(9, event: "pull_request"), run_value(10, path: "other"), run_value(11, branch: "other")], 4)?, job_page(JOBS, [default_job, job_value(22, labels: ["mac"]), job_value(23, status: "in_progress"), job_value(24, labels: ["arm", "mac"])], 4)?, run_page(PROGRESS, [default_run], 1)?]),
    Scenario(lane:, pages: [run_page(RUNS, [default_run, run_value(9)], 2)?, job_page(JOBS, [default_job, job_value(22)], 2)?, job_page("runs/9/jobs?per_page=100", [job_value(21, created: "2099-12-31T23:59:59.123Z")], 1)?, empty]),
    Scenario(lane:, pages: [run_page(RUNS, hundreds, 101)?, run_page(RUNS + "&page=2", [default_run], 101)?, jobs, empty]),
    Scenario(lane:, pages: [one, job_page(JOBS, hundred_jobs, 101)?, job_page(JOBS + "&page=2", [default_job], 101)?, empty]),
    Scenario(lane:, pages: [one, job_page(JOBS, hundred_jobs, 101)?, job_page(JOBS + "&page=2", [hundred_jobs[0]], 101)?, empty]),
    Scenario(lane:, pages: [one, job_page(JOBS, [job_value(21, created: "invalid")], 1)?, empty]),
    Scenario(lane:, pages: [one, job_page(JOBS, [job_value(21, created: "2026-13-01T00:00:00Z")], 1)?, empty]),
    Scenario(lane:, pages: [run_page(RUNS, [default_run, default_run], 2)?, empty]),
    Scenario(lane:, pages: [run_page(RUNS, hundreds, 101)?, empty]),
    Scenario(lane:, pages: [run_page(RUNS, hundreds, 101)?, run_page(RUNS + "&page=2", [default_run], 102)?, empty]),
    Scenario(lane:, pages: [one, job_page(JOBS, [default_job, default_job], 2)?, empty]),
    Scenario(lane:, pages: [run_page(RUNS, [run_value(9007199254740992)], 1)?, empty]),
    Scenario(lane:, pages: [run_page(RUNS, [], -1)?, empty]),
  ]
  let unrestricted = Lane(name: "pilot", trusted_repositories: ["owner/pilot"], trusted_workflows: ["build.yml"], trusted_refs: [], trusted_events: ["push"])
  cases += [Scenario(unrestricted, [run_page("runs?status=queued&per_page=100", [default_run], 1)?, jobs, run_page("runs?status=in_progress&per_page=100", [], 0)?])]
  let unicode = Lane(name: "pilot", trusted_repositories: ["owner/pilot"], trusted_workflows: ["build.yml"], trusted_refs: ["refs/heads/café & fix"], trusted_events: ["push"])
  cases += [Scenario(unicode, [run_page("runs?status=queued&branch=caf%C3%A9%20%26%20fix&per_page=100", [run_value(8, branch: "café & fix")], 1)?, jobs, run_page("runs?status=in_progress&branch=caf%C3%A9%20%26%20fix&per_page=100", [], 0)?])]
  let expected_all = json.read(p"deploy/observer/tests/fixtures/runner_queue.json")?.require(List[Reference])?
  assert expected_all.len() == cases.len() + 1
  for index in range(cases.len()) { verify(cases[index], expected_all[index])? }
  let non_utc = Scenario(lane:, pages: [one, job_page(JOBS, [job_value(21, created: "2026-01-01T01:00:00+01:00")], 1)?, empty])
  verify(non_utc, expected_all[cases.len()], strict_utc: true)?
}
