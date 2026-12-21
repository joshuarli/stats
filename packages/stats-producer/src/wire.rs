use deser::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub const MAX_BATCH_BYTES: usize = 64 * 1024;
pub const MAX_EVENTS: usize = 128;
pub const MAX_ACK_BYTES: usize = 4096;
pub const PRODUCER_NAME: &str = "stats-producer";
pub const PRODUCER_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireTrace {
    #[deser(rename = "traceId")]
    pub trace_id: String,
    #[deser(rename = "spanId")]
    pub span_id: String,
    #[deser(default, skip_serializing_if = Option::is_none, rename = "parentSpanId")]
    pub parent_span_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireError {
    pub code: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireDelivery {
    pub id: String,
    pub sequence: u64,
    pub accepted: u64,
    pub dropped: u64,
    pub queued: u64,
    #[deser(rename = "startedAtMs")]
    pub started_at_ms: u64,
    #[deser(rename = "atMs")]
    pub at_ms: u64,
    #[deser(default, skip_serializing_if = Option::is_none, rename = "sampledOut")]
    pub sampled_out: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireEvent {
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub delivery: Option<WireDelivery>,
    #[deser(rename = "schemaVersion")]
    pub schema_version: u8,
    #[deser(rename = "eventId")]
    pub event_id: String,
    #[deser(rename = "atMs")]
    pub at_ms: u64,
    pub operation: String,
    pub outcome: String,
    #[deser(rename = "durationMs")]
    pub duration_ms: u64,
    pub work: BTreeMap<String, u64>,
    pub release: String,
    pub service: String,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub instance: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub host: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub trace: Option<WireTrace>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub error: Option<WireError>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireFrameProducer {
    pub id: String,
    #[deser(rename = "startedAtMs")]
    pub started_at_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireFrameTotals {
    pub recorded: u64,
    pub failed: u64,
    pub invalid: u64,
    #[deser(rename = "sampledOut")]
    pub sampled_out: u64,
    #[deser(rename = "eventsDropped")]
    pub events_dropped: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireFrameOverflow {
    pub series: u64,
    pub count: u64,
    pub failed: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireFrameSeries {
    pub release: String,
    pub operation: String,
    pub outcome: String,
    #[deser(default, skip_serializing_if = Option::is_none, rename = "errorCode")]
    pub error_code: Option<String>,
    pub count: u64,
    pub kept: u64,
    #[deser(rename = "durationMsSum")]
    pub duration_ms_sum: u64,
    #[deser(rename = "durationMsMax")]
    pub duration_ms_max: u64,
    pub buckets: Vec<Vec<u64>>,
    pub work: BTreeMap<String, Vec<u64>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireFrame {
    #[deser(rename = "schemaVersion")]
    pub schema_version: u8,
    pub producer: WireFrameProducer,
    pub sequence: u64,
    #[deser(rename = "fromMs")]
    pub from_ms: u64,
    #[deser(rename = "toMs")]
    pub to_ms: u64,
    #[deser(rename = "final")]
    pub is_final: bool,
    pub totals: WireFrameTotals,
    pub series: Vec<WireFrameSeries>,
    pub overflow: WireFrameOverflow,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireProducer {
    pub name: String,
    pub version: String,
}

impl WireProducer {
    pub fn current() -> Self {
        Self { name: PRODUCER_NAME.to_owned(), version: PRODUCER_VERSION.to_owned() }
    }

    /// Bytes the field adds to a batch body: `,"producer":` and the object.
    pub fn body_bytes() -> usize {
        const KEY: usize = 12;
        KEY + PRODUCER_NAME.len() + PRODUCER_VERSION.len() + r#"{"name":"","version":""}"#.len()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WireBatch {
    pub events: Vec<WireEvent>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub producer: Option<WireProducer>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub intervals: Option<Vec<WireFrame>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize)]
pub struct WireAck {
    pub accepted: u64,
    pub duplicate: u64,
}

pub fn encode_batch(batch: &WireBatch) -> Result<Vec<u8>, String> {
    deser_json::to_string(batch).map(String::into_bytes).map_err(|error| error.to_string())
}

#[cfg(test)]
pub fn decode_batch(text: &str) -> Result<WireBatch, String> {
    deser_json::from_str(text).map_err(|error| error.to_string())
}

pub fn decode_ack(body: &[u8]) -> Option<WireAck> {
    deser_json::from_slice(body).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOLDEN: &str = include_str!("../../../fixtures/observe-ingest/golden.json");

    #[test]
    fn the_producer_field_matches_the_shared_fixture_and_is_optional() {
        let golden = include_str!("../../../fixtures/observe-ingest/golden-producer.json");
        let batch = decode_batch(golden).unwrap();
        assert_eq!(batch.producer, Some(WireProducer { name: "stats-producer".to_owned(), version: "0.4.0".to_owned() }));
        assert_eq!(encode_batch(&batch).unwrap(), golden.trim().as_bytes());
        assert_eq!(decode_batch(GOLDEN).unwrap().producer, None);
    }

    #[test]
    fn events_producer_and_intervals_encode_in_that_order_byte_for_byte() {
        let golden = include_str!("../../../fixtures/observe-ingest/golden-producer-intervals.json");
        let batch = decode_batch(golden).unwrap();
        assert!(batch.producer.is_some());
        assert_eq!(batch.intervals.as_ref().map(Vec::len), Some(3));
        assert_eq!(encode_batch(&batch).unwrap(), golden.trim().as_bytes());
    }

    #[test]
    fn the_producer_field_adds_exactly_the_bytes_the_batch_budget_reserves() {
        let batch = WireBatch { producer: Some(WireProducer::current()), ..decode_batch(GOLDEN).unwrap() };
        let text = String::from_utf8(encode_batch(&batch).unwrap()).unwrap();
        assert!(text.ends_with(&format!(r#","producer":{{"name":"stats-producer","version":"{PRODUCER_VERSION}"}}}}"#)), "{text}");
        assert_eq!(text.len() - GOLDEN.trim().len(), WireProducer::body_bytes());
    }

    #[test]
    fn the_golden_frame_round_trips_through_the_wire_types() {
        let batch = decode_batch(GOLDEN).unwrap();
        assert_eq!(batch.events.len(), 2);
        assert_eq!(batch.events[0].operation, "note.save");
        assert_eq!(batch.events[0].work.get("bytes"), Some(&1200));
        assert_eq!(encode_batch(&batch).unwrap(), GOLDEN.trim().as_bytes());
    }

    #[test]
    fn the_failing_golden_frame_round_trips_with_error_last() {
        let golden = include_str!("../../../fixtures/observe-ingest/golden-error.json");
        let batch = decode_batch(golden).unwrap();
        assert_eq!(batch.events.len(), 3);
        assert_eq!(batch.events[0].error, Some(WireError { code: "db.timeout".to_owned() }));
        assert_eq!(batch.events[2].error, None);
        assert_eq!(encode_batch(&batch).unwrap(), golden.trim().as_bytes());
    }

    #[test]
    fn delivery_evidence_matches_the_shared_fixture() {
        let golden = include_str!("../../../fixtures/observe-ingest/golden-delivery.json");
        let batch = decode_batch(golden).unwrap();
        assert_eq!(batch.events[1].delivery.as_ref().unwrap().sequence, 2);
        assert_eq!(encode_batch(&batch).unwrap(), golden.trim().as_bytes());
    }

    #[test]
    fn the_parent_span_golden_frame_round_trips_with_the_optional_field() {
        let golden = include_str!("../../../fixtures/observe-ingest/golden-parent.json");
        let batch = decode_batch(golden).unwrap();
        assert_eq!(batch.events.len(), 2);
        assert_eq!(batch.events[0].trace.as_ref().unwrap().parent_span_id.as_deref(), Some("fedcba9876543210"));
        assert_eq!(batch.events[1].trace.as_ref().unwrap().parent_span_id, None);
        assert_eq!(encode_batch(&batch).unwrap(), golden.trim().as_bytes());
    }

    #[test]
    fn optional_fields_are_omitted_and_work_is_sorted() {
        let mut event = WireEvent {
            delivery: None,
            schema_version: 1,
            event_id: "event-1".to_owned(),
            at_ms: 1,
            operation: "note.save".to_owned(),
            outcome: "ok".to_owned(),
            duration_ms: 1,
            work: BTreeMap::from([("z".to_owned(), 1), ("a".to_owned(), 2)]),
            release: "r1".to_owned(),
            service: "tansu".to_owned(),
            instance: None,
            host: None,
            trace: None,
            error: None,
        };
        let text = String::from_utf8(encode_batch(&WireBatch { events: vec![event.clone()], intervals: None, producer: None }).unwrap()).unwrap();
        assert_eq!(text, r#"{"events":[{"schemaVersion":1,"eventId":"event-1","atMs":1,"operation":"note.save","outcome":"ok","durationMs":1,"work":{"a":2,"z":1},"release":"r1","service":"tansu"}]}"#);
        event.work.clear();
        let text = String::from_utf8(encode_batch(&WireBatch { events: vec![event], intervals: None, producer: None }).unwrap()).unwrap();
        assert!(text.ends_with(r#""work":{},"release":"r1","service":"tansu"}]}"#));
    }

    #[test]
    fn an_acknowledgment_needs_both_counts() {
        assert_eq!(decode_ack(br#"{"accepted":2,"duplicate":0}"#), Some(WireAck { accepted: 2, duplicate: 0 }));
        assert_eq!(decode_ack(br#"{"accepted":2}"#), None);
        assert_eq!(decode_ack(b"not json"), None);
    }
}
