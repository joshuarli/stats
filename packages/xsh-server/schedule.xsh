##! Periodic work run beside the request workers: samples, checkpoints, probes, retention.
use jobs
use metrics_store
use observations
use probes
use runtime
use worker_state

const SAMPLE_MS = 10000
const CHECKPOINT_MS = 60000
const RETRY_MS = 60000

type PragmaRow = {busy: Int, log: Int, checkpointed: Int}
## When each job next runs, and the metrics store's retention state.
export type Plan = {sample: Int, checkpoint: Int, probe: Int, retention: Int, observe: Int, metrics: metrics_store.StoreState}

## Everything but the first probe round and checkpoint is due at startup.
export pure start(now_ms: Int) -> Plan {
  Plan(sample: now_ms, checkpoint: now_ms + CHECKPOINT_MS, probe: jobs.next_probe_at_ms(now_ms), retention: now_ms, observe: now_ms, metrics: metrics_store.default_state())
}

## The earliest due time in a plan.
export pure next_at(plan: Plan) -> Int {
  var next = plan.sample
  for at in [plan.checkpoint, plan.probe, plan.retention, plan.observe] { if at < next { next = at } }
  next
}

proc log_failure(event: Str, problem: Error) {
  eprint --flush f"""{{"event":"{event}","message":{json.encode(problem.message) ?? "null"}}}"""
}

proc truncate_wal(db: SqliteDb) -> Result[runtime.CheckpointInfo, Error] {
  let row = sqlite.rows(db, "PRAGMA wal_checkpoint(TRUNCATE)")?.require(List[PragmaRow])?[0]
  Ok(runtime.CheckpointInfo(busy: row.busy, log: row.log, checkpointed: row.checkpointed))
}

proc checkpoint(db: SqliteDb, metrics_db: SqliteDb, state_map: SharedMap) -> Result[Unit, Error] {
  let result = truncate_wal(db)?
  # A busy checkpoint reports -1 for both frame counts.
  let log = if result.log < 0 { 0 } else { result.log }
  let moved = if result.checkpointed < 0 { 0 } else { result.checkpointed }
  worker_state.set_checkpoint(state_map, result.busy, log, moved)?
  let _ = truncate_wal(metrics_db)?
}

## Run every due job once; a failed job is logged and retried at its next interval.
export proc run_due(db: SqliteDb, metrics_db: SqliteDb, subject: worker_state.Subject, state_map: SharedMap, plan: Plan, now_ms: Int) -> Plan {
  var next = plan
  if now_ms >= plan.sample {
    match sample(metrics_db, subject, plan.metrics) {
      Ok(state) => { next = {...next, metrics: state} }
      Err(problem) => { log_failure("runtime_sample_failed", problem) }
    }
    next = {...next, sample: now_ms + SAMPLE_MS}
  }
  if now_ms >= plan.checkpoint {
    if let Err(problem) = checkpoint(db, metrics_db, state_map) { log_failure("sqlite_checkpoint_failed", problem) }
    next = {...next, checkpoint: now_ms + CHECKPOINT_MS}
  }
  if now_ms >= plan.probe {
    if let Err(problem) = probes.collect(db, now_ms) { log_failure("service_probes_failed", problem) }
    next = {...next, probe: jobs.next_probe_at_ms(now_ms)}
  }
  if now_ms >= plan.retention {
    let due = match jobs.alarm(db, now_ms) {
      Ok(report) => report.nextAtMs ?? now_ms + RETRY_MS
      Err(problem) => { log_failure("alarm_failed", problem); now_ms + RETRY_MS }
    }
    next = {...next, retention: due}
  }
  if now_ms >= plan.observe {
    let due = match observations.maintain(subject.observe_dir, now_ms) {
      Ok(at) => at
      Err(problem) => { log_failure("observe_cleanup_failed", problem); now_ms + RETRY_MS }
    }
    next = {...next, observe: due}
  }
  next
}

proc sample(metrics_db: SqliteDb, subject: worker_state.Subject, state: metrics_store.StoreState) -> Result[metrics_store.StoreState, Error] {
  runtime.sample_snapshot(metrics_db, state, worker_state.snapshot(subject)?)
}
