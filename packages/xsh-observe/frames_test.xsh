use observe_codec
use observe_frames
use observe_model
use observe_schema
use observe_store
use observe_telemetry
use test_support

const T = 1793966400000
type N = {n: Int}
type S = {sequence: Int}
type EvidenceRow = {producer_id: Str, sampled_out: Int, first_event_at: Int, last_event_at: Int, last_received_at: Int}
type DigestRow = {service: Str, from_ms: Int, producer_id: Str, sequence: Int, to_ms: Int, digest: Str}
type TriggerRow = {name: Str}

proc has_gap(gaps: List[Str], needle: Str) -> Bool {
  for gap in gaps { if needle in gap { return true } }
  false
}

proc read_interval(db: SqliteDb, file: Str, from_ms: Int, to_ms: Int) -> Result[observe_store.ExternalOperationsWindow, Error] {
  let text = (p"fixtures/observe-ingest" / file).read_text()?
  let result = test_support.ingest_batch_text(db, "tansu", text, T)?
  assert result.ok
  observe_telemetry.summarize_external_operations(db, "tansu", T, from_ms, to_ms)
}

test contiguous_interval_lifetime_covers_completely {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let text = p"fixtures/observe-ingest/intervals/contiguous-lifetime.json".read_text()?
    let first = test_support.ingest_batch_text(db, "tansu", text, T)?
    assert first.ok and first.accepted == 3 and first.duplicate == 0
    let replay = test_support.ingest_batch_text(db, "tansu", text, T)?
    assert replay.ok and replay.accepted == 0 and replay.duplicate == 3
    let window = observe_store.read_external_events(db, "tansu", T, 1793966100000, 1793966280000, null, true)?
    assert window.events.is_empty()
    let frames = window.frames ?? []
    assert frames.len() == 3
    assert frames[0].frame.sequence == 1 and frames[1].frame.sequence == 2 and frames[2].frame.sequence == 3
    let events_alone = observe_store.read_external_events(db, "tansu", T, 1793966100000, 1793966280000, null, false)?
    assert events_alone.events.is_empty() and events_alone.frames == null
    let read = observe_telemetry.summarize_external_operations(db, "tansu", T, 1793966100000, 1793966280000)?
    let coverage = read.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: null, lastToMs: null)
    assert coverage.status == "complete" and coverage.complete and coverage.frames == 3
    assert coverage.totals != null and (coverage.totals ?? observe_frames.FrameWindowSummary(operations: 0, successes: 0, failures: 0)).operations == 4
    assert coverage.operations.len() == 1
    assert coverage.operations[0].operation == "note.save" and coverage.operations[0].events == 4 and coverage.operations[0].failed == 1
    assert coverage.operations[0].durationMsSum == 54 and coverage.operations[0].durationMsMax == 30
  }
}

test missing_overflow_and_idle_frame_coverage {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let missing = read_interval(db, "intervals/missing-sequence.json", 1793966220000, T)?
    let mf = missing.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: null, lastToMs: null)
    assert mf.status == "incomplete" and !mf.complete
    assert has_gap(mf.gaps, "missing sequence 2") and has_gap(mf.gaps, "missing sequence 2")
    assert mf.totals != null and (mf.totals ?? observe_frames.FrameWindowSummary(operations: 0, successes: 0, failures: 0)).operations == 2
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let overflow = read_interval(db, "intervals/overflow.json", 1793966040000, 1793966100000)?
    let of = overflow.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: null, lastToMs: null)
    assert of.status == "overflow" and !of.complete and of.operations.is_empty()
    assert of.totals != null and (of.totals ?? observe_frames.FrameWindowSummary(operations: 0, successes: 0, failures: 0)).operations == 10
    assert (of.overflow ?? observe_model.FrameOverflow(series: 0, count: 0, failed: 0)).series == 2
    assert (of.overflow ?? observe_model.FrameOverflow(series: 0, count: 0, failed: 0)).count == 9
    assert (of.overflow ?? observe_model.FrameOverflow(series: 0, count: 0, failed: 0)).failed == 1
    assert has_gap(of.gaps, "overflowed 2 series, 9 operations, 1 failed")
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let idle = read_interval(db, "intervals/empty-idle-frame.json", 1793966100000, T)?
    let inf = idle.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: null, lastToMs: null)
    assert inf.status == "complete" and inf.frames == 1
    assert inf.totals != null and (inf.totals ?? observe_frames.FrameWindowSummary(operations: 1, successes: 1, failures: 1)).operations == 0
  }
}

test sampled_out_events_without_frames_are_sampled_unframed {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let delivery = observe_model.ProducerDelivery(id: "producer-sampled", sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: T - 300000, atMs: T - 60000, sampledOut: 3)
    let event = test_support.make_event("sampled-only-00000001", T - 60000, delivery: delivery)
    assert (test_support.ingest_events(db, "tansu", [event], T)?).ok
    let read = observe_telemetry.summarize_external_operations(db, "tansu", T, T - 300000, T)?
    let coverage = read.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: null, lastToMs: null)
    assert coverage.status == "sampled-unframed" and !coverage.complete and coverage.totals == null and coverage.operations.is_empty()
    assert has_gap(coverage.gaps, "sampledOut events have no interval frames")
  }
}

test frame_lifetime_totals_and_long_missing_ranges {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let from_ms = T - 60000
    let frame = test_support.make_frame("producer-totals", from_ms, 1, from_ms, T, true, 5, 0, series: [test_support.make_series()])
    assert (test_support.ingest_events(db, "tansu", [], T, [frame])?).ok
    let read = observe_telemetry.summarize_external_operations(db, "tansu", T, from_ms, T)?
    let coverage = read.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: null, lastToMs: null)
    assert !coverage.complete and coverage.status == "incomplete" and has_gap(coverage.gaps, "reconcile")
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let from_ms = T - 120000
    let mid_ms = T - 60000
    let frames = [
      test_support.make_frame("producer-range", from_ms, 1, from_ms, mid_ms, false, 1, 0, series: [test_support.make_series(count: 1)]),
      test_support.make_frame("producer-range", from_ms, 1001, mid_ms, T, true, 2, 0, series: [test_support.make_series(count: 1)]),
    ]
    assert (test_support.ingest_events(db, "tansu", [], T, frames)?).ok
    let read = observe_telemetry.summarize_external_operations(db, "tansu", T, from_ms, T)?
    let coverage = read.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: 0, lastToMs: null)
    assert coverage.status == "incomplete" and has_gap(coverage.gaps, "missing sequences 2..1000")
    var count = 0
    for gap in coverage.gaps { if "missing sequence" in gap { count += 1 } }
    assert count == 1
  }
}

test incomplete_producer_open_clock_regression_and_alignment {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let from_ms = T - 120000
    let mid_ms = T - 60000
    let frames = [
      test_support.make_frame("producer-a", from_ms, 1, from_ms, mid_ms, false, 1, 0, series: [test_support.make_series(count: 1)]),
      test_support.make_frame("producer-a", from_ms, 2, mid_ms, T, true, 2, 0, series: [test_support.make_series(count: 1)]),
      test_support.make_frame("producer-b", from_ms - 60000, 1, from_ms - 60000, from_ms, false, 1, 0, series: [test_support.make_series(count: 1)]),
    ]
    assert (test_support.ingest_events(db, "tansu", [], T, frames)?).ok
    let read = observe_telemetry.summarize_external_operations(db, "tansu", T, from_ms, T)?
    let coverage = read.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: 0, lastToMs: null)
    assert !coverage.complete and has_gap(coverage.gaps, "producer-b")
    assert has_gap(coverage.gaps, "no final frame")
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let from_ms = T - 120000
    let mid_ms = T - 60000
    assert (test_support.ingest_events(db, "tansu", [], T, [test_support.make_frame("producer-open", from_ms, 1, from_ms, mid_ms, false, 0)])?).ok
    let read = observe_telemetry.summarize_external_operations(db, "tansu", T, mid_ms, T)?
    let coverage = read.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: 0, lastToMs: null)
    assert coverage.status == "incomplete" and !coverage.complete and coverage.totals == null and coverage.operations.is_empty()
    assert has_gap(coverage.gaps, "no final frame")
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let from_ms = T - 120000
    let mid_ms = T - 60000
    let frames = [
      test_support.make_frame("producer-regress", from_ms, 1, mid_ms, T, false, 1, 0, series: [test_support.make_series(count: 1)]),
      test_support.make_frame("producer-regress", from_ms, 2, from_ms, mid_ms, true, 2, 0, series: [test_support.make_series(count: 1)]),
    ]
    assert (test_support.ingest_events(db, "tansu", [], T, frames)?).ok
    let read = observe_telemetry.summarize_external_operations(db, "tansu", T, from_ms, T)?
    let coverage = read.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: 0, lastToMs: null)
    assert !coverage.complete and coverage.status == "incomplete" and has_gap(coverage.gaps, "clock regression")
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let start = T - 180000
    let frames = [
      test_support.make_frame("producer-align", start, 1, start, T - 120000, false, 1, 0, series: [test_support.make_series(count: 1)]),
      test_support.make_frame("producer-align", start, 2, T - 120000, T - 60000, false, 2, 0, series: [test_support.make_series(count: 1)]),
      test_support.make_frame("producer-align", start, 3, T - 60000, T, true, 3, 0, series: [test_support.make_series(count: 1)]),
    ]
    assert (test_support.ingest_events(db, "tansu", [], T, frames)?).ok
    let unaligned = observe_telemetry.summarize_external_operations(db, "tansu", T, T - 179999, T - 1)?
    assert unaligned.fromMs == T - 120000 and unaligned.toMs == T - 60000
    let coverage = unaligned.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: 0, lastToMs: null)
    assert coverage.complete and coverage.totals != null and (coverage.totals ?? observe_frames.FrameWindowSummary(operations: 0, successes: 0, failures: 0)).operations == 1
    let partial = observe_telemetry.summarize_external_operations(db, "tansu", T, T - 30000, T)?
    let pf = partial.frames ?? observe_frames.FrameCoverageSummary(status: "", complete: false, gaps: [], frames: 0, lifetimes: 0, totals: null, overflow: null, operations: [], firstAtMs: 0, lastToMs: null)
    assert !pf.complete and has_gap(pf.gaps, "clock minutes")
  }
}

test interval_frames_expire_in_bounded_cleanup {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let base = observe_codec.decode_batch(p"fixtures/observe-ingest/intervals/empty-idle-frame.json".read_text()?, "tansu", T)?.intervals[0]
    var frames: List[observe_model.IntervalFrame] = []
    for index in range(observe_model.CLEANUP_BATCH + 1) {
      frames += [observe_model.IntervalFrame(schemaVersion: 1, producer: base.producer, sequence: index + 1, fromMs: base.fromMs, toMs: base.toMs, final: true, totals: base.totals, series: [], overflow: base.overflow)]
    }
    let stored = observe_store.ingest_external(db, "tansu", [], T, frames, null)?
    assert stored.ok and stored.accepted == observe_model.CLEANUP_BATCH + 1 and stored.duplicate == 0
    let later = T + observe_model.RETENTION_MS + 1
    let first = observe_store.cleanup(db, later)?
    assert first.deleted == observe_model.CLEANUP_BATCH and first.more
    let rows = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_interval_frames")?.require(List[N])?
    assert rows[0].n == 1
    let second = observe_store.cleanup(db, later)?
    assert second.deleted == 1 and !second.more
    let after = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_interval_frames")?.require(List[N])?
    assert after[0].n == 0
    let read = observe_store.read_external_events(db, "tansu", later, null, null, null, true)?
    assert read.events.is_empty() and read.removedThroughMs == null
  }
}

test event_evidence_upserts_and_cleans_up {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let now = T
    let delivery_a = observe_model.ProducerDelivery(id: "producer-range", sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: now - 60000, atMs: now - 5000, sampledOut: null)
    let delivery_b = observe_model.ProducerDelivery(id: "producer-range", sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: now - 60000, atMs: now - 1000, sampledOut: 4)
    let delivery_c = observe_model.ProducerDelivery(id: "producer-range", sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: now - 60000, atMs: now - 2000, sampledOut: null)
    let delivery_d = observe_model.ProducerDelivery(id: "producer-range", sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: now - 60000, atMs: now + 30000, sampledOut: null)
    let events = [
      test_support.make_event("range-a", now - 5000, delivery: delivery_a),
      test_support.make_event("range-b", now - 1000, delivery: delivery_b),
    ]
    assert (test_support.ingest_events(db, "tansu", events, now)?).ok
    let row = sqlite.rows(db, "SELECT producer_id, sampled_out, first_event_at, last_event_at, last_received_at FROM observe_event_evidence")?.require(List[EvidenceRow])?
    assert row.len() == 1 and row[0].producer_id == "producer-range" and row[0].sampled_out == 1
    assert row[0].first_event_at == now - 5000 and row[0].last_event_at == now - 1000 and row[0].last_received_at == now
    assert (test_support.ingest_events(db, "tansu", [test_support.make_event("range-c", now - 2000, delivery: delivery_c)], now + 60000)?).ok
    let row2 = sqlite.rows(db, "SELECT producer_id, sampled_out, first_event_at, last_event_at, last_received_at FROM observe_event_evidence")?.require(List[EvidenceRow])?
    assert row2[0].first_event_at == now - 5000 and row2[0].last_event_at == now - 1000 and row2[0].last_received_at == now + 60000
    assert (test_support.ingest_events(db, "tansu", [test_support.make_event("range-d", now + 30000, delivery: delivery_d)], now + 60000)?).ok
    let row3 = sqlite.rows(db, "SELECT producer_id, sampled_out, first_event_at, last_event_at, last_received_at FROM observe_event_evidence")?.require(List[EvidenceRow])?
    assert row3[0].last_event_at == now + 30000 and row3[0].last_received_at == now + 60000
  }
}

test event_evidence_expires_in_bounded_cleanup {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let received_at = T - 1000
    var events: List[observe_model.ExternalEvent] = []
    for index in range(observe_model.CLEANUP_BATCH + 1) {
      let delivery = observe_model.ProducerDelivery(id: f"producer-{index}", sequence: 1, accepted: 1, dropped: 0, queued: 0, startedAtMs: T - 60000, atMs: received_at, sampledOut: if index == 0 { 2 } else { null })
      events += [test_support.make_event(f"evidence-{index}", received_at, delivery: delivery)]
    }
    let result = test_support.ingest_events(db, "tansu", events, T)?
    assert result.ok and result.accepted == observe_model.CLEANUP_BATCH + 1
    let evidence_count = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_event_evidence")?.require(List[N])?
    assert evidence_count[0].n == observe_model.CLEANUP_BATCH + 1
    let sampled_count = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_event_evidence WHERE sampled_out = 1")?.require(List[N])?
    assert sampled_count[0].n == 1
    let later = T + observe_model.RETENTION_MS + 1
    let first = observe_store.cleanup(db, later)?
    assert first.deleted == observe_model.CLEANUP_BATCH * 2 and first.more
    let remaining_events = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_external_events")?.require(List[N])?
    assert remaining_events[0].n == 1
    let remaining_evidence = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_event_evidence")?.require(List[N])?
    assert remaining_evidence[0].n == 1
    let second = observe_store.cleanup(db, later)?
    assert second.deleted == 2 and !second.more
  }
}

test frame_digests_rebuild_and_follow_frame_removal {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let text = p"fixtures/observe-ingest/intervals/contiguous-lifetime.json".read_text()?
    assert (test_support.ingest_batch_text(db, "tansu", text, T)?).ok
    let before = sqlite.rows(db, "SELECT * FROM observe_frame_digests ORDER BY service, from_ms, producer_id, sequence")?.require(List[DigestRow])?
    assert before.len() == 3
    let _ = db.execute("DROP TRIGGER observe_frame_digest_insert")?
    let _ = db.execute("DROP TRIGGER observe_frame_digest_delete")?
    let _ = db.execute("DROP TABLE observe_frame_digests")?
    observe_schema.initialize_store(db)?
    let after = sqlite.rows(db, "SELECT * FROM observe_frame_digests ORDER BY service, from_ms, producer_id, sequence")?.require(List[DigestRow])?
    assert after.len() == 3 and after[0].digest == before[0].digest and after[2].digest == before[2].digest
    let triggers = sqlite.rows(db, "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'observe_frame_digest_%' ORDER BY name")?.require(List[TriggerRow])?
    assert triggers.len() == 2
    let _ = db.execute("DELETE FROM observe_interval_frames WHERE sequence = 2")?
    let remaining = sqlite.rows(db, "SELECT * FROM observe_frame_digests ORDER BY sequence")?.require(List[DigestRow])?
    assert remaining.len() == 2
    let _ = db.execute("DROP TRIGGER observe_frame_digest_insert")?
    let _ = db.execute("DELETE FROM observe_interval_frames WHERE sequence = 3")?
    assert sqlite.rows(db, "SELECT * FROM observe_frame_digests")?.require(List[DigestRow])?.len() == 1
    observe_schema.initialize_store(db)?
    let rebuilt = sqlite.rows(db, "SELECT * FROM observe_frame_digests ORDER BY sequence")?.require(List[DigestRow])?
    assert rebuilt.len() == 1 and rebuilt[0].sequence == 1
  }
}
