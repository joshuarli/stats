##! Judge already validated project health reads. This module performs no I/O or decoding.
use display

## Failure classification for command precedence.
export enum FailureKind { Auth, Other }
## A captured, safe command failure.
export type Failure = {kind: FailureKind, code: Str, message: Str}
## Validated collector fields.
export type Collector = {lastRunAtMs: Int?, lastSuccessAtMs: Int?, lastError: Str?, stale: Bool}
## Project identity and its collector.
export type Project = {id: Str, collector: Collector}
## Validated deployment synchronization state.
export type Sync = {lastAttemptAtMs: Int, lastSuccessAtMs: Int?, error: Str?, truncated: Bool}
## Validated deployment summary.
export type Deployment = {enabled: Bool, deployments: Int, sync: Sync?}
## Observe fields used by the judgment.
export type Observe = {newestAtMs: Int?, cleanupBacklog: Int, cleanupLagMs: Int, evicted: Int, issueCapacity: Int}
## Project read or command failure.
export enum ProjectsRead { Projects(List[Project]), ProjectsFailure(Failure) }
## Deployment read, failure, or unsupported capability.
export enum DeploymentRead { DeploymentData(Deployment), DeploymentFailure(Failure), DeploymentUnsupported }
## Observe read, failure, or a project that is not observed.
export enum ObserveRead { ObserveData(Observe), ObserveFailure(Failure), NotObserved }
## The section health state.
export enum State: Str { Healthy = "healthy", Unhealthy = "unhealthy", Unavailable = "unavailable" }
## Fixed codes produced by the assessment.
export enum ReasonCode: Str {
  CollectorNever = "collector_never_succeeded", CollectorStale = "collector_stale", CollectorError = "collector_error",
  DeploymentDisabled = "deployments_not_enabled", SyncNeverAttempted = "sync_never_attempted", SyncNeverSucceeded = "sync_never_succeeded",
  SyncError = "sync_error", HistoryTruncated = "history_truncated", NotObservedCode = "not_observed", NoEvents = "no_events",
  EventsStale = "events_stale", CleanupLagging = "cleanup_lagging", IssuesEvicted = "issues_evicted", ProviderUnavailable = "provider_unavailable",
}
## A fixed judgment or a captured read failure.
export enum Reason { Known(ReasonCode, Str), ReadFailure(Failure) }
## A state and its ordered reasons.
export type Section = {state: State, reasons: List[Reason]}
## Three judgments and ordered read warnings.
export type Assessment = {collector: Section, deployments: Section, observe: Section, warnings: List[Failure]}
## A report, failure, unknown project, or inconsistent capture.
export enum Outcome { Assessed(Assessment), Failed(Failure), UnknownProject(List[Str]), InvalidCapture }

pure unavailable(reason: Reason) -> Section { {state: .Unavailable, reasons: [reason]} }
pure judged(reasons: List[Reason]) -> Section { {state: if reasons.is_empty() { .Healthy } else { .Unhealthy }, reasons} }

proc timestamp(value: Int?) -> Result[Str, Error] {
  if let ms = value { fail "timestamp outside JavaScript Date range" if ms > 8640000000000000 }
  let text = display.timestamp(value)?
  if text.starts_with("+") and text.split("-")[0].byte_len() == 6 { return Ok("+0" + text[1..]) }
  Ok(text)
}

## Render the code and message at the wire boundary.
export pure reason_json(reason: Reason) -> Map[Any] {
  match reason {
    Known(code, message) => {code: f"{code}", message}
    ReadFailure(failure) => {code: failure.code, message: failure.message}
  }
}

proc collector(value: Collector) -> Result[Section, Error] {
  let reasons: List[Reason] = collect {
    if value.lastSuccessAtMs == null { yield .Known(.CollectorNever, "the analytics collector has never completed a run") }
    if value.stale { yield .Known(.CollectorStale, f"the last successful collector run was {timestamp(value.lastSuccessAtMs)?}") }
    if let error = value.lastError { yield .Known(.CollectorError, error) }
  }
  Ok(judged(reasons))
}

pure deployment(value: Deployment) -> Section {
  guard value.enabled else { return unavailable(.Known(.DeploymentDisabled, "deployment history is not enabled for this project")) }
  let reasons: List[Reason] = collect {
    if let sync = value.sync {
      if sync.lastSuccessAtMs == null { yield .Known(.SyncNeverSucceeded, "no deployment sync has succeeded") }
      if let error = sync.error { yield .Known(.SyncError, error) }
      if sync.truncated { yield .Known(.HistoryTruncated, "the deployment list was truncated, so older deployments are missing") }
    } else { yield .Known(.SyncNeverAttempted, "deployment history has never been synced") }
  }
  judged(reasons)
}

proc observed(value: Observe, now: Int) -> Result[Section, Error] {
  let reasons: List[Reason] = collect {
    if let newest = value.newestAtMs {
      if now - newest > 3600000 { yield .Known(.EventsStale, f"the newest retained invocation is from {timestamp(newest)?}") }
    } else { yield .Known(.NoEvents, "no invocations are retained") }
    if value.cleanupBacklog > 0 and value.cleanupLagMs > 3600000 {
      let minutes = (value.cleanupLagMs.float() / 60000.0).round()?
      yield .Known(.CleanupLagging, f"{value.cleanupBacklog} expired rows are waiting {minutes} minutes")
    }
    if value.evicted > 0 { yield .Known(.IssuesEvicted, f"{value.evicted} issue groups were evicted at capacity {value.issueCapacity}") }
  }
  Ok(judged(reasons))
}

## All inputs are validated captures. Disabled deployment collection is not an attempted read.
## A caller must propagate cancellation and unexpected failures rather than capturing them here.
export proc assess(project: Str, analytics: Bool, projects: ProjectsRead, deployments: DeploymentRead, observe: ObserveRead, now: Int) -> Result[Outcome, Error] {
  return Ok(.InvalidCapture) when project == "stats" == (observe is .NotObserved)
  let attempts: List[Failure?] = collect {
    match projects { Projects(_) => yield null, ProjectsFailure(error) => yield error }
    match deployments { DeploymentData(_) => yield null, DeploymentFailure(error) => yield error, DeploymentUnsupported => {} }
    match observe { ObserveData(_) => yield null, ObserveFailure(error) => yield error, NotObserved => {} }
  }
  for item in attempts { if let error = item { return Ok(.Failed(error)) when error.kind is .Auth } }
  let failures: List[Failure] = collect { for item in attempts { if let error = item { yield error } } }
  return Ok(.Failed(failures[0])) when failures.len() == attempts.len()
  var chosen: Collector? = null
  if let .Projects(items) = projects {
    let names = [item.id for item in items]
    for item in items { if item.id == project { chosen = item.collector; break } }
    return Ok(.UnknownProject(names)) when chosen == null
  }
  let collector_section = if !analytics {
    unavailable(.Known(.ProviderUnavailable, "analytics collection is unavailable"))
  } else {
    match projects {
      ProjectsFailure(error) => unavailable(.ReadFailure(error))
      Projects(_) => { guard let selected = chosen else { fail "missing project" }; collector(selected)? }
    }
  }
  let deployment_section = match deployments {
    DeploymentData(value) => deployment(value)
    DeploymentFailure(error) => unavailable(.ReadFailure(error))
    DeploymentUnsupported => unavailable(.Known(.ProviderUnavailable, "Cloudflare deployment collection is unavailable"))
  }
  let observe_section = match observe {
    ObserveData(value) => observed(value, now)?
    ObserveFailure(error) => unavailable(.ReadFailure(error))
    NotObserved => unavailable(.Known(.NotObservedCode, "only stats is observed"))
  }
  Ok(.Assessed({collector: collector_section, deployments: deployment_section, observe: observe_section, warnings: failures}))
}
