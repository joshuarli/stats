use observe_failures
use observe_incident
use observe_model
use observe_schema
use observe_store
use test_support

const SERVICE = "stuff"
const REQUEST = "registry.request"
const M = 60000
const H = 3600000
const DAY_START = 1797638400000
const REBOOT = DAY_START + 20 * H + 13 * M
const ONSET = DAY_START + 20 * H + 16 * M
const RECOVERY = DAY_START + 24 * H + 11 * M
const LIVE_START = DAY_START + 12 * H

type Count = {events: Int, failed: Int, cancelled: Int}
type FrameBuild = {recorded: Int, failed: Int, fromMs: Int, sequence: Int, built: List[observe_model.IntervalFrame]}

pure zero() -> Count { Count(events: 0, failed: 0, cancelled: 0) }

pure outage(at_ms: Int) -> Count {
  if at_ms >= REBOOT and at_ms < ONSET { return zero() }
  if at_ms == ONSET { return Count(events: 32, failed: 30, cancelled: 0) }
  if at_ms == RECOVERY - M { return Count(events: 170, failed: 27, cancelled: 0) }
  if at_ms > ONSET and at_ms < RECOVERY { return Count(events: 547, failed: 503, cancelled: 0) }
  Count(events: 270, failed: 0, cancelled: 0)
}

pure frame_series(operation: Str, outcome: Str, count: Int) -> observe_model.FrameSeries {
  observe_model.FrameSeries(release: "r1", operation:, outcome:, errorCode: null, count:, kept: 0, durationMsSum: count, durationMsMax: 1, buckets: [[1, count]], work: {})
}

proc emit_frame(state: FrameBuild, id: Str, started: Int, end_ms: Int, is_final: Bool, to_ms: Int, count: Count, operation: Str) -> FrameBuild {
  let recorded = state.recorded + count.events
  let failed = state.failed + count.failed + count.cancelled
  let ok = count.events - count.failed - count.cancelled
  var series: List[observe_model.FrameSeries] = []
  if count.failed > 0 { series += [frame_series(operation, "error", count.failed)] }
  if count.cancelled > 0 { series += [frame_series(operation, "cancelled", count.cancelled)] }
  if ok > 0 { series += [frame_series(operation, "ok", ok)] }
  let frame = observe_model.IntervalFrame(schemaVersion: 1, producer: observe_model.FrameProducer(id:, startedAtMs: started), sequence: state.sequence + 1, fromMs: state.fromMs, toMs: to_ms, final: is_final and to_ms == end_ms, totals: observe_model.FrameTotals(recorded:, failed:, invalid: 0, sampledOut: 0, eventsDropped: 0), series:, overflow: observe_model.FrameOverflow(series: 0, count: 0, failed: 0))
  FrameBuild(recorded:, failed:, fromMs: to_ms, sequence: state.sequence + 1, built: state.built + [frame])
}

proc frames_from_counts(id: Str, started: Int, counts: List[Count], final: Bool, operation: Str = REQUEST) -> List[observe_model.IntervalFrame] {
  let end_ms = started + counts.len() * M
  var state = FrameBuild(recorded: 0, failed: 0, fromMs: started, sequence: 0, built: [])
  for index in range(counts.len()) {
    let at_ms = started + index * M
    let count = counts[index]
    if count.events > 0 {
      if state.fromMs < at_ms { state = emit_frame(state, id, started, end_ms, final, at_ms, zero(), operation) }
      state = emit_frame(state, id, started, end_ms, final, at_ms + M, count, operation)
    } else if at_ms + M - state.fromMs == 5 * M or (final and at_ms + M == end_ms) {
      state = emit_frame(state, id, started, end_ms, final, at_ms + M, zero(), operation)
    }
  }
  state.built
}

proc store_frames(db: SqliteDb, frames: List[observe_model.IntervalFrame]) -> Result[Unit, Error] {
  if frames.is_empty() { return Ok(()) }
  var max_to = 0
  for frame in frames { if frame.toMs > max_to { max_to = frame.toMs } }
  let result = observe_store.ingest_external(db, SERVICE, [], max_to, frames, null)?
  assert result.ok
  Ok(())
}

proc store_rollups(db: SqliteDb, started: Int, counts: List[Count], sender_id: Str = "", sampled: Bool = false, operation: Str = REQUEST) -> Result[Unit, Error] {
  let _ = db.execute("BEGIN")?
  for index in range(counts.len()) {
    let count = counts[index]
    if count.events > 0 {
      let _ = db.execute("INSERT INTO observe_application_rollups (service, resolution, bucket, operation_present, operation, events, failed) VALUES (?, 60000, ?, 1, ?, ?, ?)", [SERVICE, started + index * M, operation, count.events, count.failed])?
    }
  }
  let end_ms = started + counts.len() * M
  let _ = db.execute("INSERT INTO observe_event_evidence (service, producer_id, sampled_out, first_event_at, last_event_at, last_received_at) VALUES (?, ?, ?, ?, ?, ?)", [SERVICE, sender_id, if sampled { 1 } else { 0 }, started, end_ms - 1, end_ms])?
  let _ = db.execute("COMMIT")?
  Ok(())
}

proc counts_until(started: Int, until_ms: Int, kind: Str) -> List[Count] {
  var counts: List[Count] = []
  var at_ms = started
  while at_ms < until_ms {
    counts += [outage(at_ms)]
    at_ms += M
  }
  counts
}

proc read_at(db: SqliteDb, now_ms: Int, expected: Int? = null, finite: Bool = false) -> Result[observe_incident.IncidentRead, Error] {
  observe_incident.read_incident(db, SERVICE, now_ms, expected, finite)
}

proc failing_operations(read: observe_incident.IncidentRead) -> List[observe_incident.OperationIncident] {
  read.operations |> where .state == "failing"
}

proc put_outage(db: SqliteDb, until_ms: Int, use_frames: Bool) -> Result[Unit, Error] {
  let counts = counts_until(DAY_START + 8 * H, until_ms, "outage")
  if use_frames {
    let frames = frames_from_counts("reader-a", DAY_START + 8 * H, counts, false)
    store_frames(db, frames)?
    var sampled_counts: List[Count] = []
    for index in range(counts.len()) {
      let at_ms = DAY_START + 8 * H + index * M
      if outage(at_ms).failed > 0 { sampled_counts += [Count(events: 10, failed: 5, cancelled: 0)] } else { sampled_counts += [Count(events: 3, failed: 0, cancelled: 0)] }
    }
    store_rollups(db, DAY_START + 8 * H, sampled_counts, "reader-a", true)?
  } else {
    store_rollups(db, DAY_START + 8 * H, counts)?
  }
  Ok(())
}

proc assert_outage_lifecycle(use_frames: Bool) -> Result[Unit, Error] {
  # One store per observation time.
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    put_outage(db, DAY_START + 20 * H + 12 * M, use_frames)?
    let early = read_at(db, DAY_START + 20 * H + 12 * M)?
    assert early.state == "ok", early.reason
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    put_outage(db, ONSET + 2 * M, use_frames)?
    let read = read_at(db, ONSET + 2 * M)?
    assert read.state != "incident"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    put_outage(db, ONSET + 3 * M, use_frames)?
    let early = read_at(db, ONSET + 3 * M)?
    assert early.state == "incident", json.encode(early)?
    let failing = failing_operations(early)
    assert failing.len() == 1
    let operation = failing[0]
    assert operation.operation == REQUEST
    let since = operation.sinceOnset ?? observe_incident.FailureOnset(onsetMs: 0, durationMs: 0, badMinutes: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0)
    assert since.onsetMs == ONSET and since.durationMs == 3 * M and since.badMinutes == 3
    assert since.events == 1126 and since.failed == 1036 and since.cancelled == 0
    assert since.share == 1036.0 / 1126.0 and since.cancelledShare == 0.0
    assert operation.baseline != null and (operation.baseline ?? observe_incident.FailureBaseline(fromMs: 0, toMs: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)).share == 0.0
    assert (operation.baseline ?? observe_incident.FailureBaseline(fromMs: 0, toMs: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)).events > 100000
    assert operation.threshold == 0.1 and operation.current.events == 1126
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let late_now = DAY_START + 23 * H + 59 * M
    put_outage(db, late_now, use_frames)?
    let late = read_at(db, late_now)?
    assert late.state == "incident", late.reason
    let failing = failing_operations(late)
    let since = failing[0].sinceOnset ?? observe_incident.FailureOnset(onsetMs: 0, durationMs: 0, badMinutes: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0)
    assert since.onsetMs == ONSET and since.durationMs == late_now - ONSET
    assert (failing[0].baseline ?? observe_incident.FailureBaseline(fromMs: 0, toMs: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)).share == 0.0
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let cleared_now = RECOVERY + 5 * M
    put_outage(db, cleared_now, use_frames)?
    let cleared = read_at(db, cleared_now)?
    assert cleared.state == "ok", cleared.reason
    assert failing_operations(cleared).is_empty()
  }
  Ok(())
}

test registry_outage_reads_as_incident_from_rollups {
  assert_outage_lifecycle(false)?
}

test registry_outage_reads_the_same_from_frames {
  assert_outage_lifecycle(true)?
}

proc counts_linear(started: Int, until_ms: Int) -> List[Count] {
  var counts: List[Count] = []
  var at_ms = started
  while at_ms < until_ms {
    counts += [outage(at_ms)]
    at_ms += M
  }
  counts
}

test outage_longer_than_lookback_and_no_healthy_baseline {
  let now_ms = DAY_START + 23 * H
  let start = now_ms - 24 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var counts: List[Count] = []
    var at_ms = start
    while at_ms < now_ms {
      if at_ms >= now_ms - 22 * H { counts += [Count(events: 50, failed: 45, cancelled: 0)] } else { counts += [Count(events: 50, failed: 0, cancelled: 0)] }
      at_ms += M
    }
    store_rollups(db, start, counts)?
    let read = read_at(db, now_ms)?
    assert read.state == "incident", read.reason
    let failing = failing_operations(read)
    assert failing.len() == 1
    let since = failing[0].sinceOnset ?? observe_incident.FailureOnset(onsetMs: 0, durationMs: 0, badMinutes: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0)
    assert since.onsetMs == now_ms - 22 * H
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var counts: List[Count] = []
    var at_ms = start
    while at_ms < now_ms {
      counts += [Count(events: 50, failed: 45, cancelled: 0)]
      at_ms += M
    }
    store_rollups(db, start, counts)?
    let read = read_at(db, now_ms)?
    assert read.state == "unknown", read.reason
    assert read.operations.len() == 1 and read.operations[0].state == "unproven" and read.operations[0].baseline == null
  }
}

test second_outage_has_own_onset_and_baseline {
  let now_ms = DAY_START + 21 * H
  let start = now_ms - 24 * H
  let first_start = DAY_START + 14 * H
  let first_end = DAY_START + 18 * H
  let second_start = DAY_START + 20 * H + 30 * M
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var counts: List[Count] = []
    var at_ms = start
    while at_ms < now_ms {
      let bad = (at_ms >= first_start and at_ms < first_end) or at_ms >= second_start
      counts += [Count(events: 100, failed: if bad { 90 } else { 1 }, cancelled: 0)]
      at_ms += M
    }
    store_rollups(db, start, counts)?
    let read = read_at(db, now_ms)?
    let failing = failing_operations(read)
    assert failing.len() == 1
    let since = failing[0].sinceOnset ?? observe_incident.FailureOnset(onsetMs: 0, durationMs: 0, badMinutes: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0)
    assert since.onsetMs == second_start
    assert (failing[0].baseline ?? observe_incident.FailureBaseline(fromMs: 0, toMs: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)).share == 0.01
  }
}

test steady_failures_bad_minutes_and_low_traffic_are_not_incidents {
  let now_ms = DAY_START + 20 * H
  for name in ["steady 4%", "steady 30%", "one bad minute", "one large bad minute", "low traffic"] {
    let expected = if name == "low traffic" { "insufficient" } else { "clear" }
    with db = sqlite.memory()? {
      observe_schema.initialize_store(db)?
      var counts: List[Count] = []
      var at_ms = LIVE_START
      while at_ms < now_ms {
        var count = Count(events: 100, failed: 0, cancelled: 0)
        if name == "steady 4%" {
          count = Count(events: 100, failed: 4, cancelled: 0)
        } else if name == "steady 30%" {
          count = Count(events: 100, failed: 30, cancelled: 0)
        } else if name == "one bad minute" {
          count = Count(events: 100, failed: if at_ms == now_ms - 2 * M { 100 } else { 0 }, cancelled: 0)
        } else if name == "one large bad minute" {
          count = Count(events: if at_ms == now_ms - M { 5000 } else { 100 }, failed: if at_ms == now_ms - M { 5000 } else { 0 }, cancelled: 0)
        } else if name == "low traffic" {
          if at_ms % (10 * M) == 0 { count = Count(events: 1, failed: if at_ms >= now_ms - H { 1 } else { 0 }, cancelled: 0) } else { count = zero() }
        }
        counts += [count]
        at_ms += M
      }
      let frames = frames_from_counts("reader-a", LIVE_START, counts, false)
      store_frames(db, frames)?
      let read = read_at(db, now_ms)?
      assert read.state == "ok" or read.state == "idle", f"{name}: {read.state}"
      assert read.operations.len() == 1 and read.operations[0].state == expected, f"{name}: {read.operations[0].state} {read.operations[0].reason}"
    }
  }
}

test noisy_baseline_judges_rise {
  let now_ms = DAY_START + 20 * H
  for failed in [25, 60] {
    let expected = if failed == 25 { "ok" } else { "incident" }
    with db = sqlite.memory()? {
      observe_schema.initialize_store(db)?
      var counts: List[Count] = []
      var at_ms = LIVE_START
      while at_ms < now_ms {
        counts += [Count(events: 100, failed: if at_ms >= now_ms - 10 * M { failed } else { 10 }, cancelled: 0)]
        at_ms += M
      }
      store_frames(db, frames_from_counts("reader-a", LIVE_START, counts, false))?
      let read = read_at(db, now_ms)?
      assert read.state == expected, f"{failed}: {read.state} {read.reason}"
    }
  }
}

test onset_includes_climbing_minutes {
  let now_ms = DAY_START + 20 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < now_ms {
      let failed = if at_ms >= now_ms - 6 * M { 90 } else if at_ms >= now_ms - 10 * M { 15 } else { 0 }
      counts += [Count(events: 100, failed:, cancelled: 0)]
      at_ms += M
    }
    store_frames(db, frames_from_counts("reader-a", LIVE_START, counts, false))?
    let read = read_at(db, now_ms)?
    let failing = failing_operations(read)
    assert failing.len() == 1
    let since = failing[0].sinceOnset ?? observe_incident.FailureOnset(onsetMs: 0, durationMs: 0, badMinutes: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0)
    assert since.onsetMs == now_ms - 10 * M
  }
}

test idle_silent_and_stopped_producers_read_differently {
  let now_ms = DAY_START + 20 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let end = now_ms - 4 * M
    var counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < end { counts += [zero()]; at_ms += M }
    store_frames(db, frames_from_counts("reader-a", LIVE_START, counts, false))?
    let read = read_at(db, now_ms)?
    assert read.state == "idle", read.reason
    assert read.producers.reporting == 1
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let last_ms = now_ms - 12 * M
    var counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < last_ms { counts += [Count(events: 100, failed: 0, cancelled: 0)]; at_ms += M }
    store_frames(db, frames_from_counts("reader-a", LIVE_START, counts, false))?
    let before = read_at(db, last_ms + 7 * M)?
    assert before.producers.state == "reporting"
    let read = read_at(db, now_ms)?
    assert read.state == "silent", read.reason
    assert read.producers.silent.len() == 1
    assert read.producers.silent[0].id == "reader-a" and read.producers.silent[0].startedAtMs == LIVE_START
    assert read.producers.silent[0].lastReportedMs == last_ms and read.producers.silent[0].silentMs == 12 * M
    assert read.operations.is_empty()
    let later = read_at(db, now_ms + 3 * 86400000)?
    assert later.state == "silent", later.reason
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let end = now_ms - H
    var counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < end { counts += [Count(events: 100, failed: 0, cancelled: 0)]; at_ms += M }
    store_frames(db, frames_from_counts("reader-a", LIVE_START, counts, true))?
    let read = read_at(db, now_ms)?
    assert read.state == "stopped", read.reason
  }
}

test planned_restart_is_neither_incident_nor_silence {
  let now_ms = DAY_START + 20 * H
  let restart_ms = now_ms - 20 * M
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < now_ms {
      let failed = if at_ms == restart_ms - M or at_ms == restart_ms { 60 } else { 0 }
      counts += [Count(events: 100, failed:, cancelled: 0)]
      at_ms += M
    }
    var before_restart: List[Count] = []
    var index = 0
    while LIVE_START + index * M < restart_ms { before_restart += [counts[index]]; index += 1 }
    var after_restart: List[Count] = []
    while LIVE_START + index * M < now_ms { after_restart += [counts[index]]; index += 1 }
    var frames: List[observe_model.IntervalFrame] = []
    for name in ["a", "b"] {
      frames += frames_from_counts(f"{name}-1", LIVE_START, before_restart, true)
      frames += frames_from_counts(f"{name}-2", restart_ms, after_restart, false)
    }
    store_frames(db, frames)?
    assert (read_at(db, restart_ms + 2 * M)?.state == "ok")
    assert (read_at(db, now_ms)?.state == "ok")
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < now_ms { counts += [Count(events: 100, failed: 0, cancelled: 0)]; at_ms += M }
    var before_restart: List[Count] = []
    var after_restart: List[Count] = []
    var index = 0
    while LIVE_START + index * M < restart_ms { before_restart += [counts[index]]; index += 1 }
    while LIVE_START + index * M < now_ms { after_restart += [counts[index]]; index += 1 }
    var frames: List[observe_model.IntervalFrame] = []
    for name in ["a", "b"] {
      frames += frames_from_counts(f"{name}-1", LIVE_START, before_restart, true)
      frames += frames_from_counts(f"{name}-2", restart_ms, after_restart, false)
    }
    let c_end = restart_ms - 5 * M
    var c_counts: List[Count] = []
    var c_at = LIVE_START
    while c_at < c_end { c_counts += [Count(events: 100, failed: 0, cancelled: 0)]; c_at += M }
    frames += frames_from_counts("c-1", LIVE_START, c_counts, false)
    store_frames(db, frames)?
    let read = read_at(db, now_ms)?
    assert read.state == "silent", read.reason
    assert read.producers.silent.len() == 1 and read.producers.silent[0].id == "c-1"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var killed_counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < restart_ms { killed_counts += [Count(events: 100, failed: 0, cancelled: 0)]; at_ms += M }
    var next_counts: List[Count] = []
    at_ms = restart_ms + M
    while at_ms < now_ms { next_counts += [Count(events: 100, failed: 0, cancelled: 0)]; at_ms += M }
    var frames: List[observe_model.IntervalFrame] = []
    frames += frames_from_counts("killed", LIVE_START, killed_counts, false)
    frames += frames_from_counts("next", restart_ms + M, next_counts, false)
    store_frames(db, frames)?
    assert read_at(db, now_ms)?.state == "ok"
  }
}

proc steady_counts(started: Int, until_ms: Int, events: Int = 100, failed: Int = 0, cancelled: Int = 0) -> List[Count] {
  var counts: List[Count] = []
  var at_ms = started
  while at_ms < until_ms {
    counts += [Count(events:, failed:, cancelled:)]
    at_ms += M
  }
  counts
}

test insufficient_coverage_and_gaps_are_unknown {
  let now_ms = DAY_START + 20 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let read = read_at(db, now_ms)?
    assert read.state == "unknown" and read.producers.state == "unknown"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    store_rollups(db, LIVE_START, steady_counts(LIVE_START, now_ms, events: 10, failed: 5), "sampler", true)?
    let read = read_at(db, now_ms)?
    assert read.state == "unknown"
    assert read.gaps[0] == "a producer sends sampled events and no interval frames, so its failure share is not known"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    store_frames(db, frames_from_counts("reader-a", LIVE_START, steady_counts(LIVE_START, now_ms), false))?
    store_rollups(db, LIVE_START, steady_counts(LIVE_START, now_ms), "", false, "legacy.job")?
    let read = read_at(db, now_ms)?
    assert read.state == "unknown"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let frames = frames_from_counts("reader-a", LIVE_START, steady_counts(LIVE_START, now_ms), false)
    var changed = frames[0..frames.len() - 1]
    let last = frames[frames.len() - 1]
    changed += [observe_model.IntervalFrame(schemaVersion: 1, producer: last.producer, sequence: last.sequence, fromMs: last.fromMs, toMs: last.toMs, final: last.final, totals: last.totals, series: last.series, overflow: observe_model.FrameOverflow(series: 1, count: 9, failed: 9))]
    store_frames(db, changed)?
    let read = read_at(db, now_ms)?
    assert "9 operations" in read.reason and "overflowed" in read.reason
  }
}

test cancellations_are_reported_beside_failures {
  let now_ms = DAY_START + 20 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let start = DAY_START + 8 * H
    store_frames(db, frames_from_counts("stream", start, steady_counts(start, now_ms, events: 100, cancelled: 100), false))?
    let read = read_at(db, now_ms)?
    assert read.state == "ok", read.reason
    let operation = read.operations[0]
    assert operation.state == "clear"
    assert operation.current.events == 500 and operation.current.failed == 0 and operation.current.cancelled == 500
    assert operation.current.share == 0.0 and operation.current.cancelledShare == 1.0
    assert !operation.cancellationRise
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let start = DAY_START + 8 * H
    var counts: List[Count] = []
    var at_ms = start
    while at_ms < ONSET + 3 * M {
      if at_ms >= ONSET { counts += [Count(events: 100, failed: 60, cancelled: 30)] } else { counts += [Count(events: 100, failed: 0, cancelled: 0)] }
      at_ms += M
    }
    store_frames(db, frames_from_counts("reader-a", start, counts, false))?
    let read = read_at(db, ONSET + 3 * M)?
    assert read.state == "incident", read.reason
    let failing = failing_operations(read)
    assert failing.len() == 1
    let operation = failing[0]
    assert operation.current.events == 500 and operation.current.failed == 180 and operation.current.cancelled == 90
    assert operation.current.share == 180.0 / 410.0 and operation.current.cancelledShare == 90.0 / 500.0
    assert operation.cancellationRise
    assert (operation.cancellationBaseline ?? observe_incident.FailureBaseline(fromMs: 0, toMs: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)).cancelledShare == 0.0
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let start = DAY_START + 8 * H
    var counts: List[Count] = []
    var at_ms = start
    while at_ms < ONSET + 3 * M {
      if at_ms >= ONSET { counts += [Count(events: 100, failed: 0, cancelled: 100)] } else { counts += [Count(events: 100, failed: 0, cancelled: 0)] }
      at_ms += M
    }
    store_frames(db, frames_from_counts("reader-a", start, counts, false))?
    let read = read_at(db, ONSET + 3 * M)?
    assert read.state == "cancelling", read.reason
    let operation = read.operations[0]
    assert operation.state == "cancelling" and operation.current.cancelled == 300 and operation.cancellationRise
  }
}

test expected_producers_suppress_silence_only_when_enough_report {
  let now_ms = DAY_START + 20 * H
  let last_ms = now_ms - 12 * M
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    store_frames(db, frames_from_counts("dead", LIVE_START, steady_counts(LIVE_START, last_ms), false))?
    store_frames(db, frames_from_counts("live", LIVE_START, steady_counts(LIVE_START, now_ms), false))?
    let unset = read_at(db, now_ms)?
    assert unset.state == "silent", unset.reason
    assert unset.producers.reporting == 1 and unset.producers.expected == null
    let enough = read_at(db, now_ms, 1)?
    assert enough.state == "ok", enough.reason
    assert enough.producers.state == "reporting" and enough.producers.reporting == 1 and enough.producers.expected == 1
    assert enough.producers.silentCount == 1 and enough.producers.silent[0].id == "dead"
    let short = read_at(db, now_ms, 2)?
    assert short.state == "silent", short.reason
    assert short.producers.state == "silent" and short.producers.expected == 2
  }
}

test missing_producers_are_reported_with_coverage {
  let now_ms = DAY_START + 20 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var frames = frames_from_counts("reader-a", LIVE_START, steady_counts(LIVE_START, now_ms), false)
    frames += frames_from_counts("reader-b", LIVE_START, steady_counts(LIVE_START, now_ms), false)
    var quiet_counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < now_ms { quiet_counts += [zero()]; at_ms += M }
    frames += frames_from_counts("publisher", LIVE_START, quiet_counts, false, "publish")
    store_frames(db, frames)?
    let read = read_at(db, now_ms, 3)?
    assert read.state == "ok", read.reason
    let coverage = read.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))
    assert coverage.state == "sufficient" and coverage.reason == "3 of 3 expected producers reported"
    assert coverage.fromMs == now_ms - 7 * M and coverage.toMs == now_ms and coverage.expected == 3 and coverage.basis == "declared"
    assert coverage.reported == 3 and coverage.unframed == 0
    assert coverage.missing.count == 0 and coverage.missing.unidentified == 0 and coverage.missing.producers.is_empty()
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var frames = frames_from_counts("reader-a", LIVE_START, steady_counts(LIVE_START, now_ms), false)
    frames += frames_from_counts("reader-b", LIVE_START, steady_counts(LIVE_START, now_ms), false)
    store_frames(db, frames)?
    let read = read_at(db, now_ms, 3)?
    assert read.state == "insufficient-coverage", read.reason
    let coverage = read.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))
    assert coverage.state == "insufficient" and coverage.reported == 2
    assert coverage.missing.count == 1 and coverage.missing.unidentified == 1 and coverage.missing.producers.is_empty()
    let undeclared = read_at(db, now_ms)?
    assert undeclared.state == "ok", undeclared.reason
    assert (undeclared.coverage ?? coverage).basis == "recent-lifetimes"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let last_ms = now_ms - 12 * M
    store_frames(db, frames_from_counts("reader-a", LIVE_START, steady_counts(LIVE_START, now_ms), false))?
    store_frames(db, frames_from_counts("reader-b", LIVE_START, steady_counts(LIVE_START, last_ms), false))?
    let read = read_at(db, now_ms)?
    assert read.state == "silent", read.reason
    let coverage = read.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))
    assert coverage.state == "insufficient"
    assert coverage.missing.count == 1 and coverage.missing.unidentified == 0 and coverage.missing.producers.len() == 1
    assert coverage.missing.producers[0].id == "reader-b" and coverage.missing.producers[0].silentMs == 12 * M
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < now_ms {
      counts += [Count(events: 100, failed: if at_ms >= now_ms - 10 * M { 90 } else { 0 }, cancelled: 0)]
      at_ms += M
    }
    store_frames(db, frames_from_counts("reader-a", LIVE_START, counts, false))?
    let read = read_at(db, now_ms, 2)?
    assert read.state == "incident", read.reason
    assert (read.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))).state == "insufficient"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    store_frames(db, frames_from_counts("reader-a", LIVE_START, steady_counts(LIVE_START, now_ms, events: 100, failed: 90), false))?
    let read = read_at(db, now_ms, 2)?
    assert read.state == "unknown", read.reason
    assert read.operations[0].state == "unproven"
  }
}

test restart_gets_time_to_report_and_no_producer_is_insufficient {
  let restart_ms = DAY_START + 20 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    store_frames(db, frames_from_counts("a-1", LIVE_START, steady_counts(LIVE_START, restart_ms), true))?
    store_frames(db, frames_from_counts("b-1", LIVE_START, steady_counts(LIVE_START, restart_ms), true))?
    let during = read_at(db, restart_ms + 2 * M, 2)?
    assert (during.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))).state == "unknown"
    assert during.state != "insufficient-coverage"
    let gone = read_at(db, restart_ms + 8 * M, 2)?
    assert gone.state == "insufficient-coverage", gone.reason
    assert (gone.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))).reported == 0
    store_frames(db, frames_from_counts("a-2", restart_ms, steady_counts(restart_ms, restart_ms + 8 * M), false))?
    store_frames(db, frames_from_counts("b-2", restart_ms, steady_counts(restart_ms, restart_ms + 8 * M), false))?
    assert (read_at(db, restart_ms + 8 * M, 2)?.state == "ok")
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let read = read_at(db, restart_ms, 2)?
    assert read.state == "insufficient-coverage", read.reason
    let coverage = read.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))
    assert coverage.missing.count == 2 and coverage.missing.unidentified == 2 and coverage.missing.producers.is_empty()
  }
}

test producer_without_frames_is_never_missing {
  let now_ms = DAY_START + 20 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let start = DAY_START + 8 * H
    store_rollups(db, start, steady_counts(start, now_ms), "old-a", false)?
    let read = read_at(db, now_ms, 2)?
    assert read.state == "ok", read.reason
    let coverage = read.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))
    assert coverage.state == "unknown" and coverage.reported == 0 and coverage.unframed == 1
    let idle = read_at(db, now_ms + H, 2)?
    assert idle.state == "unknown"
    assert (idle.coverage ?? coverage).state == "unknown"
  }
}

test finite_service_never_reads_silent_or_short {
  let now_ms = DAY_START + 20 * H
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let end = now_ms - 30 * M
    var counts: List[Count] = []
    var at_ms = LIVE_START
    while at_ms < end { counts += [Count(events: 1, failed: 0, cancelled: 0)]; at_ms += M }
    store_frames(db, frames_from_counts("reader-a", LIVE_START, counts, false))?
    assert (read_at(db, now_ms)?.state == "silent")
    let ended = read_at(db, now_ms, null, true)?
    assert ended.state == "idle" and "cannot say whether every run finished" in ended.reason
    assert ended.producers.state == "stopped" and ended.producers.stopped == 1 and ended.producers.silentCount == 0 and ended.producers.silent.is_empty()
    let coverage = ended.coverage ?? observe_incident.ProducerCoverage(state: "", reason: "", fromMs: 0, toMs: 0, expected: null, basis: null, reported: 0, unframed: 0, missing: observe_incident.MissingProducers(count: 0, unidentified: 0, producers: []))
    assert coverage.state == "unknown" and coverage.missing.count == 0
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let never = read_at(db, now_ms, null, true)?
    assert never.state == "idle" and never.producers.state == "unknown"
    var counts: List[Count] = []
    var at_ms = now_ms - 3 * H
    while at_ms < now_ms {
      counts += [Count(events: 50, failed: if at_ms >= now_ms - 10 * M { 45 } else { 0 }, cancelled: 0)]
      at_ms += M
    }
    store_rollups(db, now_ms - 3 * H, counts)?
    assert (read_at(db, now_ms, null, true)?.state == "incident")
  }
}

test fewest_reporting_accounts_for_restarts_and_silence {
  let spans = [observe_incident.ProducerSpan(id: "a", fromMs: 0, toMs: 60000), observe_incident.ProducerSpan(id: "b", fromMs: 0, toMs: 60000)]
  assert observe_incident.fewest_reporting(spans, 0, 60000) == 2
  assert observe_incident.fewest_reporting([], 0, 60000) == 0
  let windows = [observe_incident.ProducerSpan(id: "a", fromMs: 0, toMs: 60000), observe_incident.ProducerSpan(id: "a", fromMs: 60000, toMs: 120000)]
  assert observe_incident.fewest_reporting(windows, 0, 120000) == 1
}
