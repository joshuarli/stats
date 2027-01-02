##! Helpers shared by observe package tests.
use observe_codec
use observe_failures
use observe_model
use observe_schema
use observe_store

## Builds the common fixture event with optional fields overridden by name.
export pure make_event(id: Str, at_ms: Int, operation: Str = "note.save", outcome: Str = "ok", duration: Int = 42, service: Str = "tansu", release: Str = "r1", work: Map[Int] = {}, instance: Str? = null, host: Str? = null, trace: observe_model.ExternalTrace? = null, error: observe_model.ExternalError? = null, diagnostics: observe_model.ExternalDiagnostics? = null, delivery: observe_model.ProducerDelivery? = null, schema: Int = 1) -> observe_model.ExternalEvent {
  observe_model.ExternalEvent(delivery:, schemaVersion: schema, eventId: id, atMs: at_ms, operation:, outcome:, durationMs: duration, work:, release:, service:, instance:, host:, trace:, error:, diagnostics:)
}

## Builds one frame series with default histogram and work values.
export pure make_series(release: Str = "1.0.0", operation: Str = "note.save", outcome: Str = "ok", error_code: Str? = null, count: Int = 1, kept: Int = 1, duration_sum: Int = 5, duration_max: Int = 5, buckets: List[List[Int]] = [[5, 1]], work: Map[List[Int]] = {}) -> observe_model.FrameSeries {
  observe_model.FrameSeries(release:, operation:, outcome:, errorCode: error_code, count:, kept:, durationMsSum: duration_sum, durationMsMax: duration_max, buckets:, work:)
}

## Builds one interval frame with explicit totals and series.
export pure make_frame(producer_id: Str, started_at: Int, sequence: Int, from_ms: Int, to_ms: Int, final: Bool = false, recorded: Int = 0, failed: Int = 0, invalid: Int = 0, sampled_out: Int = 0, dropped: Int = 0, series: List[observe_model.FrameSeries] = [], overflow: observe_model.FrameOverflow = observe_model.FrameOverflow(series: 0, count: 0, failed: 0)) -> observe_model.IntervalFrame {
  observe_model.IntervalFrame(schemaVersion: 1, producer: observe_model.FrameProducer(id: producer_id, startedAtMs: started_at), sequence:, fromMs: from_ms, toMs: to_ms, final:, totals: observe_model.FrameTotals(recorded:, failed:, invalid:, sampledOut: sampled_out, eventsDropped: dropped), series:, overflow:)
}

## Ingests events directly through the store with derived failures.
export proc ingest_events(db: SqliteDb, service: Str, events: List[observe_model.ExternalEvent], now_ms: Int, frames: List[observe_model.IntervalFrame] = [], producer: observe_model.ProducerPackage? = null) -> Result[observe_store.IngestOutcome, Error] {
  observe_store.ingest_external(db, service, observe_failures.receive_events(service, events), now_ms, frames, producer)
}

## Decodes and ingests one batch body against a service and clock.
export proc ingest_batch_text(db: SqliteDb, service: Str, text: Str, now_ms: Int) -> Result[observe_store.IngestOutcome, Error] {
  let batch = observe_codec.decode_batch(text, service, now_ms)?
  observe_store.ingest_external(db, service, observe_failures.receive_events(service, batch.events), now_ms, batch.intervals, batch.producer)
}

## Reads a whole text file as bytes and text through Path.
export proc read_text(path: Path) -> Result[Str, Error] {
  path.read_text()
}

## Canonicalizes JSON text for semantic comparison.
export pure canonical_json(text: Str) -> Result[Str, Error] {
  Ok(json.encode(json.decode(text)?)?)
}
