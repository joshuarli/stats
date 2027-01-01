const REFERENCE = r"""import {readFileSync} from 'node:fs'; import {queuedJobs} from './deploy/observer/runners.mjs'; const v=JSON.parse(readFileSync(process.argv[1], 'utf8')); try {const jobs=await queuedJobs(async (repo,path)=>{const p=v.pages.find(x=>x.repo===repo&&x.path===path); if(!p)throw Error('missing page');return p.result},v.lane,v.labels); process.stdout.write(JSON.stringify({ok:true,jobs}));} catch {process.stdout.write(JSON.stringify({ok:false,jobs:[]}));}"""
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

proc verify(file: Path, scenario: Scenario, strict_utc = false) -> Result[Unit, Error] {
  let input = json.encode({lane: scenario.lane, labels: ["mac", "arm"], pages: scenario.pages})?
  file.write(input)
  let oracle = run.capture --text --timeout=5s node --input-type=module -e $REFERENCE $file
  assert oracle.status.ok
  let expected = json.decode(oracle.stdout)?.require(Reference)?
  let actual = run.capture --text --timeout=5s xsh deploy/observer/runner-queue.xsh -- $file
  if strict_utc {
    assert expected.ok and expected.jobs.len() == 1
    assert !actual.status.ok and actual.stdout == ""
  } else if expected.ok {
    assert actual.status.ok
    assert json.decode(actual.stdout)?.require(List[Pending])? == expected.jobs
  } else {
    assert !actual.status.ok
    assert actual.stdout == ""
  }
}

test offline_queue_matches_node [fs, process, time, error] { |ctx|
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
  let file = test.temp_dir(ctx, name: "runner-queue")? / "input.json"
  for scenario in cases { verify(file, scenario) }
  let non_utc = Scenario(lane:, pages: [one, job_page(JOBS, [job_value(21, created: "2026-01-01T01:00:00+01:00")], 1)?, empty])
  verify(file, non_utc, strict_utc: true)
}
