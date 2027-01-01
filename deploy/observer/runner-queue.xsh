type Lane = {name: Str, trusted_repositories: List[Str], trusted_workflows: List[Str], trusted_refs: List[Str], trusted_events: List[Str]}
type Page = {repo: Str, path: Str, result: Any}
type Input = {lane: Lane, labels: List[Str], pages: List[Page]}
type Run = {id: Int, event: Str?, path: Str?, head_branch: Str?}
type Job = {id: Int, status: Str?, labels: List[Str]?, created_at: Str?}
type RunPage = {total_count: Int, workflow_runs: List[Run]}
type JobPage = {total_count: Int, jobs: List[Job]}
type Pending = {lane: Str, id: Int, created: Str}

pure encode_branch(value: Str) -> Str {
  let hex = "0123456789ABCDEF"
  let allowed = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"
  var output = ""
  for byte in bytes.from_text(value) {
    if (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or (byte >= 48 and byte <= 57) or byte in [45, 95, 46, 33, 126, 42, 39, 40, 41] {
      var index = 0
      for candidate in bytes.from_text(allowed) {
        if candidate == byte { output += allowed[index..index + 1]; break }
        index += 1
      }
    } else {
      let hi = byte / 16
      let lo = byte % 16
      output += f"%{hex[hi..hi + 1]}{hex[lo..lo + 1]}"
    }
  }
  output
}

proc valid_date(value: Str) -> Result[Bool, Error] {
  let size = value.byte_len()
  return false when size < 20 or size > 30
  if value[4..5] != "-" or value[7..8] != "-" or value[10..11] != "T" or value[13..14] != ":" or value[16..17] != ":" or value[size - 1..size] != "Z" { return false }
  return false when size > 20 and (size < 22 or value[19..20] != ".")
  for i in range(size) {
    continue when i in [4, 7, 10, 13, 16, size - 1] or (size > 20 and i == 19)
    let byte = bytes.from_text(value).byte_at(i) ?? 0
    return false when byte < 48 or byte > 57
  }
  let year = value[0..4] as Int
  let month = value[5..7] as Int
  let day = value[8..10] as Int
  let hour = value[11..13] as Int
  let minute = value[14..16] as Int
  let second = value[17..19] as Int
  if month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59 { return false }
  time.from_calendar(year, month, day, hour:, minute:, second:, utc: true, normalize: true) is Ok(_)
}

proc page(pages: List[Page], repo: Str, path: Str) -> Result[Any, Error] {
  let matches = [p for p in pages if p.repo == repo and p.path == path]
  fail "missing or duplicate page" unless matches.len() == 1
  matches[0].result
}

pure safe_id(id: Int) -> Bool { id >= -9007199254740991 and id <= 9007199254740991 }

proc run_list(pages: List[Page], repo: Str, path: Str) -> Result[List[Run], Error] {
  var rows: List[Run] = []
  var ids: Set[Str] = set.empty()
  var total = -1
  for index in range(100) {
    let suffix = if index == 0 { "" } else { f"&page={index + 1}" }
    let current = page(pages, repo, path + suffix)?.require(RunPage)?
    if total == -1 { total = current.total_count }
    fail "incomplete runs" if total < 0 or total > 10000 or total != current.total_count
    for row in current.workflow_runs {
      let key = f"{row.id}"
      fail "invalid runs" if !safe_id(row.id) or key in ids
      ids = ids.add(key)
      rows += [row]
    }
    return rows when rows.len() == total
    fail "incomplete runs" if rows.len() > total or current.workflow_runs.len() != 100
  }
  fail "too many run pages"
}

proc job_list(pages: List[Page], repo: Str, path: Str) -> Result[List[Job], Error] {
  var rows: List[Job] = []
  var ids: Set[Str] = set.empty()
  var total = -1
  for index in range(100) {
    let suffix = if index == 0 { "" } else { f"&page={index + 1}" }
    let current = page(pages, repo, path + suffix)?.require(JobPage)?
    if total == -1 { total = current.total_count }
    fail "incomplete jobs" if total < 0 or total > 10000 or total != current.total_count
    for row in current.jobs {
      let key = f"{row.id}"
      fail "invalid jobs" if !safe_id(row.id) or key in ids
      ids = ids.add(key)
      rows += [row]
    }
    return rows when rows.len() == total
    fail "incomplete jobs" if rows.len() > total or current.jobs.len() != 100
  }
  fail "too many job pages"
}

proc queued(input: Input) -> Result[List[Pending], Error] {
  let lane = input.lane
  var pending: List[Pending] = []
  var positions: Map[Int] = {}
  var selected_runs = 0
  var scanned_jobs = 0
  var branch = ""
  if lane.trusted_refs.len() == 1 and lane.trusted_refs[0].starts_with("refs/heads/") {
    branch = "&branch=" + encode_branch(lane.trusted_refs[0][11..])
  }
  for repo in lane.trusted_repositories {
    for status in ["queued", "in_progress"] {
      let path = f"runs?status={status}{branch}&per_page=100"
      for workflow in run_list(input.pages, repo, path)? {
        guard let event = workflow.event else { continue }
        guard let workflow_path = workflow.path else { continue }
        if !(event in lane.trusted_events) or !(workflow_path in lane.trusted_workflows) { continue }
        if !lane.trusted_refs.is_empty() {
          guard let head = workflow.head_branch else { fail "invalid branch" }
          continue unless f"refs/heads/{head}" in lane.trusted_refs
        }
        selected_runs += 1
        fail "too many selected runs" if selected_runs > 2000
        let job_path = f"runs/{workflow.id}/jobs?per_page=100"
        let jobs = job_list(input.pages, repo, job_path)?
        scanned_jobs += jobs.len()
        fail "too many scanned jobs" if scanned_jobs > 10000
        for job in jobs {
          guard job.status == "queued" else { continue }
          guard let labels = job.labels else { fail "invalid job labels" }
          continue when labels.len() != input.labels.len()
          var matches = true
          for label in input.labels { if !(label in labels) { matches = false } }
          continue unless matches
          guard let created = job.created_at else { fail "invalid job date" }
          fail "invalid job date" unless valid_date(created)
          let record = Pending(lane: lane.name, id: job.id, created:)
          let key = f"{job.id}"
          if key in positions { pending[positions[key]] = record } else { positions[key] = pending.len(); pending += [record] }
        }
      }
    }
  }
  pending
}

cli main(file: Path) {
  fail "input too large" if file.metadata()?.size > 4194304
  let input = json.decode(file.read_text()?)?.require(Input)?
  fail "too many pages or repositories" if input.pages.len() > 2000 or input.lane.trusted_repositories.len() > 100
  print (json.encode(queued(input)?)?)
}
