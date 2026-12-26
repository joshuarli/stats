use stats_producer::{format_traceparent, parse_traceparent, sampled_trace_flags, trace_flags_sampled, OperationEvent, Producer, ProducerConfig, ProducerStats, Trace};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

struct Receiver {
    endpoint: String,
    request: mpsc::Receiver<Vec<u8>>,
}

fn read_request(stream: &mut TcpStream) -> Vec<u8> {
    stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
    let mut data = Vec::new();
    let mut buffer = [0_u8; 4096];
    loop {
        let read = stream.read(&mut buffer).unwrap_or(0);
        if read == 0 {
            break;
        }
        data.extend_from_slice(&buffer[..read]);
        if let Some(index) = data.windows(4).position(|window| window == b"\r\n\r\n") {
            let headers = String::from_utf8_lossy(&data[..index + 4]).to_ascii_lowercase();
            let length = headers.lines().find_map(|line| line.strip_prefix("content-length:")).and_then(|value| value.trim().parse::<usize>().ok()).unwrap_or(0);
            while data.len() < index + 4 + length {
                let read = stream.read(&mut buffer).unwrap_or(0);
                if read == 0 {
                    break;
                }
                data.extend_from_slice(&buffer[..read]);
            }
            break;
        }
    }
    data
}

fn receiver_with(responses: Vec<Vec<u8>>, on_request: impl Fn(usize) + Send + 'static) -> Receiver {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let (sender, request) = mpsc::channel();
    thread::spawn(move || {
        for (index, response) in responses.into_iter().enumerate() {
            let (mut stream, _) = listener.accept().unwrap();
            let data = read_request(&mut stream);
            on_request(index);
            let answer = if response.is_empty() { stored_answer(&data) } else { response };
            sender.send(data).unwrap();
            let _ = stream.write_all(&answer);
        }
    });
    Receiver { endpoint: format!("http://{address}"), request }
}

/// Stands for the answer of a receiver that stored every event and frame of the batch, whatever it holds.
fn stored_all() -> Vec<u8> {
    Vec::new()
}

fn stored_answer(request: &[u8]) -> Vec<u8> {
    let body = split(request).1;
    let count = body.matches(r#""eventId":"#).count() + body.matches(r#""fromMs":"#).count();
    response("202 Accepted", &format!(r#"{{"accepted":{count},"duplicate":0}}"#))
}

fn receiver(responses: Vec<Vec<u8>>) -> Receiver {
    receiver_with(responses, |_| {})
}

fn hanging() -> Receiver {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let (sender, request) = mpsc::channel();
    thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let data = read_request(&mut stream);
        sender.send(data).unwrap();
        thread::sleep(Duration::from_millis(200));
    });
    Receiver { endpoint: format!("http://{address}"), request }
}

fn response(status: &str, body: &str) -> Vec<u8> {
    format!("HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).into_bytes()
}

fn split(request: &[u8]) -> (String, String) {
    let index = request.windows(4).position(|window| window == b"\r\n\r\n").unwrap();
    (String::from_utf8_lossy(&request[..index + 4]).to_ascii_lowercase(), String::from_utf8_lossy(&request[index + 4..]).into_owned())
}

fn config(endpoint: &str) -> ProducerConfig {
    let mut config = ProducerConfig::new(endpoint, "tansu", "ingest-token", "9df651c1a2b3");
    config.flush_interval = Duration::from_secs(60);
    config.timeout = Duration::from_secs(2);
    config.max_retries = 0;
    config.backoff_base = Duration::from_millis(1);
    config.max_retry_after = Duration::from_secs(5);
    config
}

fn event(operation: &str, bytes: u64) -> OperationEvent {
    let mut event = OperationEvent::new(operation, "ok", 1);
    event.work.insert("bytes".to_owned(), bytes);
    event
}

fn zeros() -> ProducerStats {
    ProducerStats { queued: 0, dropped: 0, sent: 0, duplicates: 0, batches: 0, retries: 0, last_error: None }
}

#[test]
fn sends_a_batch_and_reads_the_ack() {
    let receiver = receiver(vec![response("202 Accepted", r#"{"accepted":2,"duplicate":0}"#)]);
    let producer = Producer::new(config(&receiver.endpoint)).unwrap();
    producer.record(event("note.save", 1));
    producer.record(event("note.search", 2));
    producer.flush().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let (headers, body) = split(&request);
    assert!(headers.starts_with("post /ingest/observe/v1/tansu/batches http/1.1"), "{headers}");
    assert!(headers.contains("authorization: bearer ingest-token"), "{headers}");
    assert!(headers.contains("content-type: application/json"), "{headers}");
    assert!(body.contains(r#""operation":"note.save""#), "{body}");
    assert!(body.contains(r#""operation":"note.search""#), "{body}");
    assert!(body.contains(&format!(r#"],"producer":{{"name":"stats-producer","version":"{}"}}}}"#, env!("CARGO_PKG_VERSION"))), "{body}");
    let stats = producer.stats();
    assert_eq!(stats.sent, 2);
    assert_eq!(stats.batches, 1);
    assert_eq!(stats.dropped, 0);
    assert_eq!(stats.last_error, None);
    producer.shutdown().unwrap();
}

#[test]
fn a_timeout_is_dropped_after_the_retry_budget() {
    let receiver = hanging();
    let mut config = config(&receiver.endpoint);
    config.timeout = Duration::from_millis(20);
    let producer = Producer::new(config).unwrap();
    producer.record(event("note.save", 1));
    producer.flush().unwrap();
    let stats = producer.stats();
    assert_eq!(stats.dropped, 1);
    assert_eq!(stats.last_error.as_deref(), Some("timeout_or_network"));
    receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
}

#[test]
fn a_malformed_success_body_is_retried_and_then_dropped() {
    let receiver = receiver(vec![response("200 OK", "not json"), response("200 OK", "not json")]);
    let mut config = config(&receiver.endpoint);
    config.max_retries = 1;
    let producer = Producer::new(config).unwrap();
    producer.record(event("note.save", 1));
    producer.flush().unwrap();
    let stats = producer.stats();
    assert_eq!(stats.dropped, 1);
    assert_eq!(stats.last_error.as_deref(), Some("malformed_response"));
    assert_eq!(stats.retries, 1);
    assert!(receiver.request.recv_timeout(Duration::from_secs(2)).is_ok());
    assert!(receiver.request.recv_timeout(Duration::from_secs(2)).is_ok());
}

#[test]
fn an_acknowledgment_that_does_not_account_for_every_event_is_not_delivery() {
    for counts in [r#"{"accepted":0,"duplicate":0}"#, r#"{"accepted":1,"duplicate":0}"#, r#"{"accepted":2,"duplicate":1}"#] {
        let receiver = receiver(vec![response("200 OK", counts)]);
        let producer = Producer::new(config(&receiver.endpoint)).unwrap();
        producer.record(event("note.save", 1));
        producer.record(event("note.search", 2));
        producer.flush().unwrap();
        let stats = producer.stats();
        assert_eq!((stats.dropped, stats.sent, stats.batches), (2, 0, 0), "{counts}");
        assert_eq!(stats.last_error.as_deref(), Some("malformed_response"));
    }
}

#[test]
fn a_retryable_status_is_retried_and_then_accepted() {
    let receiver = receiver(vec![
        response("503 Service Unavailable", "{}"),
        response("202 Accepted", r#"{"accepted":1,"duplicate":0}"#),
    ]);
    let mut config = config(&receiver.endpoint);
    config.max_retries = 2;
    let producer = Producer::new(config).unwrap();
    producer.record(event("note.save", 1));
    producer.flush().unwrap();
    let stats = producer.stats();
    assert_eq!(stats.sent, 1);
    assert_eq!(stats.retries, 1);
    assert_eq!(stats.dropped, 0);
    assert!(receiver.request.recv_timeout(Duration::from_secs(2)).is_ok());
    assert!(receiver.request.recv_timeout(Duration::from_secs(2)).is_ok());
}

#[test]
fn queue_overflow_drops_the_oldest_event() {
    let receiver = receiver(vec![response("202 Accepted", r#"{"accepted":2,"duplicate":0}"#)]);
    let mut config = config(&receiver.endpoint);
    config.queue_limit = 2;
    config.batch_size = 128;
    let producer = Producer::new(config).unwrap();
    producer.record(event("note.save", 1));
    producer.record(event("note.save", 2));
    producer.record(event("note.save", 3));
    assert_eq!(producer.stats().dropped, 1);
    producer.flush().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let body = split(&request).1;
    assert!(!body.contains(r#""bytes":1"#), "{body}");
    assert!(body.contains(r#""bytes":2"#), "{body}");
    assert!(body.contains(r#""bytes":3"#), "{body}");
}

#[test]
fn shutdown_flushes_and_then_refuses_new_events() {
    let receiver = receiver(vec![response("202 Accepted", r#"{"accepted":1,"duplicate":0}"#)]);
    let producer = Producer::new(config(&receiver.endpoint)).unwrap();
    producer.record(event("note.save", 1));
    producer.shutdown().unwrap();
    assert!(receiver.request.recv_timeout(Duration::from_secs(2)).is_ok());
    producer.record(event("note.save", 2));
    let stats = producer.stats();
    assert_eq!(stats.dropped, 1);
    assert_eq!(stats.last_error.as_deref(), Some("closed"));
}

#[test]
fn a_rotated_token_is_used_on_the_retry() {
    let holder: Arc<Mutex<Option<Arc<Producer>>>> = Arc::new(Mutex::new(None));
    let rotated = Arc::clone(&holder);
    let receiver = receiver_with(
        vec![response("401 Unauthorized", "{}"), response("202 Accepted", r#"{"accepted":1,"duplicate":0}"#)],
        move |index| {
            if index == 0 {
                if let Some(producer) = rotated.lock().unwrap().as_ref() {
                    producer.replace_token("new-token".to_owned());
                }
            }
        },
    );
    let mut settings = config(&receiver.endpoint);
    settings.max_retries = 1;
    let producer = Arc::new(Producer::new(settings).unwrap());
    *holder.lock().unwrap() = Some(Arc::clone(&producer));
    producer.record(event("note.save", 1));
    producer.flush().unwrap();
    let first = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let second = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    assert!(split(&first).0.contains("authorization: bearer ingest-token"));
    assert!(split(&second).0.contains("authorization: bearer new-token"));
    let stats = producer.stats();
    assert_eq!(stats.sent, 1);
    assert_eq!(stats.retries, 1);
    assert_eq!(stats.dropped, 0);
}

#[test]
fn a_token_read_from_a_file_with_a_line_break_replaces_the_old_one() {
    let receiver = receiver(vec![stored_all(), stored_all()]);
    let producer = Producer::new(config(&receiver.endpoint)).unwrap();
    assert!(!producer.replace_token("ingest-token\n".to_owned()));
    assert!(!producer.replace_token("\n".to_owned()));
    for token in ["ingest-token", "rotated"] {
        producer.replace_token(format!("{token}\n"));
        producer.record(event("note.save", 1));
        producer.flush().unwrap();
        assert_eq!((producer.stats().dropped, producer.stats().last_error), (0, None), "{token}");
        let headers = split(&receiver.request.recv_timeout(Duration::from_secs(2)).unwrap()).0;
        assert!(headers.contains(&format!("authorization: bearer {token}\r\n")), "{headers}");
    }
}

#[test]
fn an_unconfigured_producer_is_a_no_op() {
    let producer = Producer::new(ProducerConfig::default()).unwrap();
    producer.record(event("note.save", 1));
    producer.flush().unwrap();
    assert_eq!(producer.stats(), zeros());
    producer.shutdown().unwrap();
    assert_eq!(producer.stats(), zeros());
}

fn failing(error_code: Option<&str>, outcome: &str) -> OperationEvent {
    let mut event = OperationEvent::new("note.save", outcome, 1);
    event.error_code = error_code.map(str::to_owned);
    event
}

#[test]
fn an_error_code_is_sent_after_the_other_fields() {
    let receiver = receiver(vec![response("202 Accepted", r#"{"accepted":1,"duplicate":0}"#)]);
    let producer = Producer::new(config(&receiver.endpoint)).unwrap();
    let mut event = failing(Some("db.timeout"), "error");
    event.trace = Some(Trace { trace_id: "0123456789abcdef0123456789abcdef".to_owned(), span_id: "0123456789abcdef".to_owned(), parent_span_id: None, sampled: None });
    event.event_id = Some("e1".to_owned());
    event.at_ms = Some(1);
    producer.record(event);
    producer.flush().unwrap();
    let (_, body) = split(&receiver.request.recv_timeout(Duration::from_secs(2)).unwrap());
    assert!(body.contains(r#""sequence":1,"accepted":1,"dropped":0,"queued":0"#));
    let (_, event_body) = body.split_once(r#","schemaVersion":"#).unwrap();
    assert_eq!(
        format!(r#"{{"events":[{{"schemaVersion":{event_body}"#),
        format!(r#"{{"events":[{{"schemaVersion":1,"eventId":"e1","atMs":1,"operation":"note.save","outcome":"error","durationMs":1,"work":{{}},"release":"9df651c1a2b3","service":"tansu","trace":{{"traceId":"0123456789abcdef0123456789abcdef","spanId":"0123456789abcdef"}},"error":{{"code":"db.timeout"}}}}],"producer":{{"name":"stats-producer","version":"{}"}}}}"#, env!("CARGO_PKG_VERSION"))
    );
    producer.shutdown().unwrap();
}

#[test]
fn an_invalid_error_code_or_one_on_an_ok_event_is_dropped() {
    let receiver = receiver(vec![response("202 Accepted", r#"{"accepted":1,"duplicate":0}"#)]);
    let producer = Producer::new(config(&receiver.endpoint)).unwrap();
    let too_long = "a".repeat(65);
    let rejected = [
        failing(Some("db.timeout"), "ok"),
        failing(Some(""), "error"),
        failing(Some("db timeout"), "error"),
        failing(Some("DbTimeout"), "error"),
        failing(Some("1timeout"), "error"),
        failing(Some(&too_long), "error"),
    ];
    let count = rejected.len() as u64;
    for event in rejected {
        producer.record(event);
    }
    producer.flush().unwrap();
    let stats = producer.stats();
    assert_eq!((stats.dropped, stats.sent, stats.batches), (count, 0, 0));
    assert_eq!(stats.last_error.as_deref(), Some("invalid_event"));
    producer.record(failing(Some(&"a".repeat(64)), "error"));
    producer.flush().unwrap();
    assert_eq!(producer.stats().sent, 1);
    producer.shutdown().unwrap();
}

#[test]
fn steady_sub_batch_arrivals_do_not_restart_the_flush_deadline() {
    let receiver = receiver(vec![response("202 Accepted", r#"{"accepted":5,"duplicate":0}"#)]);
    let mut settings = config(&receiver.endpoint);
    settings.flush_interval = Duration::from_millis(250);
    let producer = Producer::new(settings).unwrap();
    producer.record(event("note.save", 1));
    let mut arrivals = 1;
    loop {
        match receiver.request.recv_timeout(Duration::from_millis(50)) {
            Ok(_) => break,
            Err(mpsc::RecvTimeoutError::Timeout) => {
                arrivals += 1;
                assert!(arrivals <= 10, "sub-batch traffic postponed the flush");
                producer.record(event("note.save", 1));
            }
            Err(error) => panic!("receiver failed: {error}"),
        }
    }
    producer.shutdown().unwrap();
}

use deser::Deserialize;
use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};

#[derive(Debug, Clone, PartialEq, Deserialize)]
struct TestTotals {
    recorded: u64,
    failed: u64,
    invalid: u64,
    #[deser(rename = "sampledOut")]
    sampled_out: u64,
    #[deser(rename = "eventsDropped")]
    events_dropped: u64,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
struct TestOverflow {
    series: u64,
    count: u64,
    failed: u64,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
struct TestSeries {
    release: String,
    operation: String,
    outcome: String,
    #[deser(default, rename = "errorCode")]
    error_code: Option<String>,
    count: u64,
    kept: u64,
    #[deser(rename = "durationMsSum")]
    duration_ms_sum: u64,
    #[deser(rename = "durationMsMax")]
    duration_ms_max: u64,
    buckets: Vec<Vec<u64>>,
    work: BTreeMap<String, Vec<u64>>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
struct TestFrame {
    sequence: u64,
    #[deser(rename = "fromMs")]
    from_ms: u64,
    #[deser(rename = "toMs")]
    to_ms: u64,
    #[deser(rename = "final")]
    is_final: bool,
    totals: TestTotals,
    series: Vec<TestSeries>,
    overflow: TestOverflow,
}

fn intervals_text(text: &str) -> String {
    let marker = "\"intervals\":";
    match text.find(marker) {
        Some(index) => {
            let start = index + marker.len();
            let end = text.rfind('}').unwrap();
            text[start..end].to_owned()
        }
        None => "[]".to_owned(),
    }
}

fn parse_frames(body: &str) -> Vec<TestFrame> {
    let text = intervals_text(body);
    if text == "[]" {
        Vec::new()
    } else {
        deser_json::from_str(&text).unwrap()
    }
}

fn fixture_intervals(text: &str) -> String {
    intervals_text(text.trim())
}

fn clock() -> (Arc<AtomicU64>, u64) {
    let clock = Arc::new(AtomicU64::new(0));
    (clock, 0)
}

fn fixture_config(endpoint: &str, clock: &Arc<AtomicU64>, producer_id: &str) -> ProducerConfig {
    let mut settings = config(endpoint);
    settings.release = "1.0.0".to_owned();
    settings.frames = true;
    settings.batch_size = 128;
    settings.flush_interval = Duration::from_secs(60);
    settings.producer_id = Some(producer_id.to_owned());
    let clock = Arc::clone(clock);
    settings.now_ms = Some(Arc::new(move || clock.load(Ordering::Relaxed)));
    settings
}

fn ok_event(operation: &str, duration_ms: u64) -> OperationEvent {
    OperationEvent::new(operation, "ok", duration_ms)
}

fn with_work(mut event: OperationEvent, key: &str, value: u64) -> OperationEvent {
    event.work.insert(key.to_owned(), value);
    event
}

fn error_event(operation: &str, duration_ms: u64, code: &str) -> OperationEvent {
    let mut event = OperationEvent::new(operation, "error", duration_ms);
    event.error_code = Some(code.to_owned());
    event
}

#[test]
fn reproduces_the_shared_contiguous_lifetime_interval_frames_byte_for_byte() {
    let (clock, _) = clock();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-tansu-1")).unwrap();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    producer.record(with_work(ok_event("note.save", 12), "bytes", 1200));
    clock.store(1_793_966_110_000, Ordering::Relaxed);
    producer.record(with_work(ok_event("note.save", 30), "bytes", 1200));
    clock.store(1_793_966_160_000, Ordering::Relaxed);
    producer.record(error_event("note.save", 5, "db.timeout"));
    clock.store(1_793_966_170_000, Ordering::Relaxed);
    producer.record(with_work(ok_event("note.save", 7), "bytes", 600));
    clock.store(1_793_966_280_000, Ordering::Relaxed);
    producer.shutdown().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let body = split(&request).1;
    assert_eq!(intervals_text(&body), fixture_intervals(include_str!("../../../fixtures/observe-ingest/intervals/contiguous-lifetime.json")));
}

#[test]
fn reproduces_the_shared_histogram_interval_frame_byte_for_byte() {
    let (clock, _) = clock();
    clock.store(1_793_966_340_000, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-hist-1")).unwrap();
    for duration_ms in [0_u64, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 30, 31, 32, 33, 62, 63, 64] {
        producer.record(ok_event("hist.edges", duration_ms));
    }
    clock.store(1_793_966_400_000, Ordering::Relaxed);
    producer.shutdown().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let body = split(&request).1;
    assert_eq!(intervals_text(&body), fixture_intervals(include_str!("../../../fixtures/observe-ingest/intervals/histogram-edges.json")));
}

#[test]
fn reproduces_the_shared_empty_idle_and_duplicate_interval_frames_byte_for_byte() {
    {
        let (clock, _) = clock();
        clock.store(1_793_966_100_000, Ordering::Relaxed);
        let receiver = receiver(vec![stored_all()]);
        let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-idle-1")).unwrap();
        clock.store(1_793_966_400_000, Ordering::Relaxed);
        producer.shutdown().unwrap();
        let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(intervals_text(&split(&request).1), fixture_intervals(include_str!("../../../fixtures/observe-ingest/intervals/empty-idle-frame.json")));
    }
    {
        let (clock, _) = clock();
        clock.store(1_793_966_340_000, Ordering::Relaxed);
        let receiver = receiver(vec![stored_all()]);
        let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-dup-1")).unwrap();
        producer.record(ok_event("note.save", 8));
        clock.store(1_793_966_400_000, Ordering::Relaxed);
        producer.shutdown().unwrap();
        let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(intervals_text(&split(&request).1), fixture_intervals(include_str!("../../../fixtures/observe-ingest/intervals/duplicate-frame.json")));
    }
}

#[test]
fn reproduces_the_shared_restart_at_sequence_one_frames_byte_for_byte() {
    let (clock, _) = clock();
    clock.store(1_793_966_040_000, Ordering::Relaxed);
    let receiver_old = receiver(vec![stored_all()]);
    let producer_old = Producer::new(fixture_config(&receiver_old.endpoint, &clock, "producer-old")).unwrap();
    producer_old.record(ok_event("note.save", 10));
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    producer_old.shutdown().unwrap();
    let old_frames = intervals_text(&split(&receiver_old.request.recv_timeout(Duration::from_secs(2)).unwrap()).1);

    let receiver_new = receiver(vec![stored_all()]);
    let producer_new = Producer::new(fixture_config(&receiver_new.endpoint, &clock, "producer-new")).unwrap();
    producer_new.record(ok_event("note.save", 9));
    producer_new.record(ok_event("note.save", 11));
    clock.store(1_793_966_160_000, Ordering::Relaxed);
    producer_new.shutdown().unwrap();
    let new_frames = intervals_text(&split(&receiver_new.request.recv_timeout(Duration::from_secs(2)).unwrap()).1);
    let produced = format!("[{},{}]", old_frames.trim_matches(['[', ']']), new_frames.trim_matches(['[', ']']));
    assert_eq!(produced, fixture_intervals(include_str!("../../../fixtures/observe-ingest/intervals/restart-sequence-1.json")));
}

fn aggregate_signature(frames: &[TestFrame]) -> Vec<(String, String, String, Option<String>, u64, u64, u64, Vec<Vec<u64>>, BTreeMap<String, Vec<u64>>)> {
    frames.iter().flat_map(|frame| frame.series.iter().map(|series| (
        series.release.clone(), series.operation.clone(), series.outcome.clone(), series.error_code.clone(),
        series.count, series.duration_ms_sum, series.duration_ms_max, series.buckets.clone(), series.work.clone(),
    ))).collect()
}

fn sample_run(rate: f64) -> (Vec<TestFrame>, String) {
    let (clock, _) = clock();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let mut settings = fixture_config(&receiver.endpoint, &clock, &format!("producer-sample-{rate}"));
    settings.sample.insert("note.save".to_owned(), rate);
    let producer = Producer::new(settings).unwrap();
    for index in 0..120_u64 {
        producer.record(with_work(ok_event("note.save", (index % 40) + 1), "bytes", index));
    }
    for _ in 0..30 {
        producer.record(error_event("note.save", 5, "db.timeout"));
    }
    clock.store(1_793_966_160_000, Ordering::Relaxed);
    producer.shutdown().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let body = split(&request).1;
    (parse_frames(&body), body)
}

#[test]
fn aggregate_frame_counts_durations_buckets_and_work_match_at_rates_one_tenth_and_hundredth() {
    let (one, one_body) = sample_run(1.0);
    let (tenth, tenth_body) = sample_run(0.1);
    let (hundredth, hundredth_body) = sample_run(0.01);
    assert_eq!(one.len(), 1);
    assert_eq!(tenth.len(), 1);
    assert_eq!(hundredth.len(), 1);
    assert_eq!(aggregate_signature(&one), aggregate_signature(&tenth));
    assert_eq!(aggregate_signature(&one), aggregate_signature(&hundredth));
    for frames in [&one, &tenth, &hundredth] {
        assert_eq!((frames[0].totals.recorded, frames[0].totals.failed), (150, 30));
        assert_eq!(frames[0].series.iter().find(|series| series.outcome == "ok").unwrap().count, 120);
        assert_eq!(frames[0].series.iter().find(|series| series.outcome == "error").unwrap().count, 30);
    }
    let kept_at = |frames: &[TestFrame], body: &str| {
        let ok = frames[0].series.iter().find(|series| series.outcome == "ok").unwrap();
        let error = frames[0].series.iter().find(|series| series.outcome == "error").unwrap();
        (ok.kept, error.kept, frames[0].totals.sampled_out, body.matches("\"eventId\":").count())
    };
    assert_eq!(kept_at(&one, &one_body), (120, 5, 25, 125));
    assert_eq!(kept_at(&tenth, &tenth_body), (12, 5, 133, 17));
    assert_eq!(kept_at(&hundredth, &hundredth_body), (1, 5, 144, 6));
    for (frames, body) in [(&one, &one_body), (&tenth, &tenth_body), (&hundredth, &hundredth_body)] {
        let stamped = format!("\"sampledOut\":{}", frames[0].totals.sampled_out);
        assert_eq!(body.matches(&stamped).count() as u64, body.matches("\"eventId\":").count() as u64 + 1);
    }
}

#[test]
fn with_frames_and_sampling_disabled_the_wire_body_has_no_intervals_or_sampled_out() {
    let (clock, _) = clock();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    let receiver = receiver(vec![response("202 Accepted", r#"{"accepted":1,"duplicate":0}"#)]);
    let mut settings = config(&receiver.endpoint);
    settings.now_ms = Some(std::sync::Arc::new(move || clock.load(Ordering::Relaxed)));
    let producer = Producer::new(settings).unwrap();
    producer.record(event("note.save", 3));
    producer.shutdown().unwrap();
    let body = split(&receiver.request.recv_timeout(Duration::from_secs(2)).unwrap()).1;
    assert!(body.starts_with("{\"events\":["));
    assert!(!body.contains("\"intervals\""));
    assert!(!body.contains("\"sampledOut\""));
}

#[test]
fn failure_detail_sampling_keeps_first_five_a_minute_then_one_in_a_hundred_per_operation_and_code() {
    let (clock, _) = clock();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let mut settings = fixture_config(&receiver.endpoint, &clock, "producer-failures-1");
    settings.sample.insert("note.save".to_owned(), 0.1);
    let producer = Producer::new(settings).unwrap();
    for _ in 0..300 {
        producer.record(error_event("note.save", 5, "db.timeout"));
    }
    for _ in 0..5 {
        producer.record(error_event("note.save", 5, "other.code"));
    }
    clock.store(1_793_966_160_000, Ordering::Relaxed);
    producer.record(error_event("note.save", 5, "db.timeout"));
    clock.store(1_793_966_160_001, Ordering::Relaxed);
    producer.shutdown().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let body = split(&request).1;
    let frames = parse_frames(&body);
    assert_eq!(frames.len(), 2);
    let first = &frames[0];
    let timeout = first.series.iter().find(|series| series.error_code.as_deref() == Some("db.timeout")).unwrap();
    let other = first.series.iter().find(|series| series.error_code.as_deref() == Some("other.code")).unwrap();
    assert_eq!((timeout.count, timeout.kept), (300, 7));
    assert_eq!((other.count, other.kept), (5, 5));
    assert_eq!((first.totals.recorded, first.totals.failed, first.totals.sampled_out), (305, 305, 293));
    let second = &frames[1];
    assert_eq!((second.series[0].count, second.series[0].kept), (1, 1));
    assert_eq!((second.totals.recorded, second.totals.sampled_out), (306, 293));
}

#[test]
fn success_and_failure_detail_queues_are_bounded_separately() {
    fn run(storm: &str) -> (String, u64) {
        let receiver = receiver(vec![stored_all()]);
        let mut settings = config(&receiver.endpoint);
        settings.queue_limit = 2;
        settings.batch_size = 128;
        settings.flush_interval = Duration::from_secs(60);
        settings.sample.insert("note.save".to_owned(), 1.0);
        settings.sample.insert("note.other".to_owned(), 1.0);
        let producer = Producer::new(settings).unwrap();
        if storm == "failures" {
            let mut first = ok_event("note.save", 1);
            first.event_id = Some("ok-1".to_owned());
            let mut second = ok_event("note.save", 1);
            second.event_id = Some("ok-2".to_owned());
            producer.record(first);
            producer.record(second);
            for index in 0..10 {
                let mut event = error_event("note.other", 1, &format!("e{index}"));
                event.event_id = Some(format!("fail-{index}"));
                producer.record(event);
            }
        } else {
            let mut failure = error_event("note.other", 1, "e0");
            failure.event_id = Some("fail-0".to_owned());
            producer.record(failure);
            for index in 0..10 {
                let mut event = ok_event("note.save", 1);
                event.event_id = Some(format!("ok-{index}"));
                producer.record(event);
            }
        }
        producer.shutdown().unwrap();
        let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
        let body = split(&request).1;
        (body, producer.stats().dropped)
    }
    let (failures_body, failures_dropped) = run("failures");
    for present in ["ok-1", "ok-2", "fail-8", "fail-9"] {
        assert!(failures_body.contains(&format!("\"eventId\":\"{present}\"")), "{failures_body}");
    }
    assert!(!failures_body.contains("\"eventId\":\"fail-0\""));
    assert_eq!(failures_dropped, 8);
    let (successes_body, successes_dropped) = run("successes");
    for present in ["fail-0", "ok-8", "ok-9"] {
        assert!(successes_body.contains(&format!("\"eventId\":\"{present}\"")), "{successes_body}");
    }
    assert!(!successes_body.contains("\"eventId\":\"ok-0\""));
    assert!(!successes_body.contains("\"intervals\""));
    assert_eq!(successes_dropped, 8);
}

#[test]
fn frames_hold_at_most_fifteen_unsent_frames_and_drop_the_oldest() {
    let (clock, _) = clock();
    let start = 1_793_966_100_000_u64;
    clock.store(start, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-frame-queue-1")).unwrap();
    for index in 0..17_u64 {
        clock.store(start + index * 60_000, Ordering::Relaxed);
        producer.record(ok_event("note.save", index + 1));
    }
    producer.shutdown().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let frames = parse_frames(&split(&request).1);
    assert_eq!(frames.iter().map(|frame| frame.sequence).collect::<Vec<_>>(), (3..=17).collect::<Vec<_>>());
    assert_eq!(frames[0].from_ms, start + 2 * 60_000);
    assert!(frames.last().unwrap().is_final);
    assert_eq!(frames.last().unwrap().totals.recorded, 17);
}

#[test]
fn retries_resend_an_immutable_frame_batch_byte_for_byte() {
    let (clock, _) = clock();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    let receiver = receiver(vec![
        response("503 Service Unavailable", "{}"),
        response("202 Accepted", r#"{"accepted":2,"duplicate":0}"#),
    ]);
    let mut settings = fixture_config(&receiver.endpoint, &clock, "producer-retry-frame-1");
    settings.max_retries = 2;
    settings.backoff_base = Duration::from_millis(1);
    let producer = Producer::new(settings).unwrap();
    let mut event = ok_event("note.save", 3);
    event.event_id = Some("event-1".to_owned());
    producer.record(event);
    clock.store(1_793_966_160_000, Ordering::Relaxed);
    producer.shutdown().unwrap();
    let first = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let second = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let first_body = split(&first).1;
    let second_body = split(&second).1;
    assert_eq!(first_body, second_body);
    assert!(first_body.contains("\"intervals\":"));
    assert_eq!(parse_frames(&first_body).iter().map(|frame| frame.sequence).collect::<Vec<_>>(), vec![1]);
    assert_eq!(producer.stats().retries, 1);
    assert_eq!(producer.stats().sent, 2);
}

#[test]
fn frames_beyond_thirty_two_series_account_overflow() {
    let (clock, _) = clock();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-overflow-1")).unwrap();
    for index in 0..40 {
        producer.record(error_event(&format!("op{index}"), 1, "e.x"));
    }
    clock.store(1_793_966_160_000, Ordering::Relaxed);
    producer.shutdown().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let frames = parse_frames(&split(&request).1);
    let frame = &frames[0];
    assert_eq!(frame.series.len(), 32);
    assert_eq!((frame.overflow.series, frame.overflow.count, frame.overflow.failed), (8, 8, 8));
    assert_eq!((frame.totals.recorded, frame.totals.failed), (40, 40));
    assert_eq!(frame.series.iter().map(|series| series.count).sum::<u64>() + frame.overflow.count, 40);
}

#[test]
fn frames_whose_series_exceed_48_kib_move_the_remaining_series_into_overflow() {
    let (clock, _) = clock();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let mut settings = fixture_config(&receiver.endpoint, &clock, "producer-byte-overflow-1");
    let operations: Vec<String> = (0..32).map(|index| format!("op{index}")).collect();
    for operation in &operations {
        settings.sample.insert(operation.clone(), 0.0);
    }
    let producer = Producer::new(settings).unwrap();
    let work: BTreeMap<String, u64> = (0..16).map(|index| (format!("k{index}{}", "a".repeat(29)), 1_000_000_000_000)).collect();
    let durations: Vec<u64> = (0..=100_u64).map(|bucket| {
        if bucket < 8 {
            bucket
        } else {
            let relative = bucket - 8;
            let power = 3 + relative / 4;
            (1_u64 << power) + (relative % 4) * (1_u64 << (power - 2))
        }
    }).collect();
    for operation in &operations {
        for &duration_ms in &durations {
            let mut event = ok_event(operation, duration_ms);
            event.work = work.clone();
            producer.record(event);
        }
    }
    clock.store(1_793_966_160_000, Ordering::Relaxed);
    producer.shutdown().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let frames = parse_frames(&split(&request).1);
    let frame = frames.last().unwrap();
    assert!(!frame.series.is_empty() && frame.series.len() <= 32);
    assert!(frame.overflow.series > 0);
    assert_eq!(frame.totals.recorded, 32 * durations.len() as u64);
    assert_eq!(frame.totals.sampled_out, 32 * durations.len() as u64);
    assert_eq!(frame.series.iter().map(|series| series.count).sum::<u64>() + frame.overflow.count, 32 * durations.len() as u64);
}

#[derive(Debug, Deserialize)]
struct SamplingFixture {
    operation: String,
    rates: Vec<SamplingRate>,
}

#[derive(Debug, Deserialize)]
struct SamplingRate {
    rate: f64,
    cases: Vec<SamplingCase>,
}

#[derive(Debug, Deserialize)]
struct SamplingCase {
    #[deser(rename = "traceId")]
    trace_id: String,
    outcome: String,
    #[deser(default, rename = "errorCode")]
    error_code: Option<String>,
    keep: bool,
}

fn event_ids(body: &str) -> Vec<String> {
    let marker = "\"eventId\":\"";
    let mut ids = Vec::new();
    let mut rest = body;
    while let Some(index) = rest.find(marker) {
        let tail = &rest[index + marker.len()..];
        let end = tail.find('"').unwrap();
        ids.push(tail[..end].to_owned());
        rest = &tail[end..];
    }
    ids.sort();
    ids
}

#[test]
fn success_sampling_and_failure_retention_match_the_shared_cross_language_vectors() {
    let fixture: SamplingFixture = deser_json::from_str(include_str!("../../../fixtures/observe-ingest/sampling.json")).unwrap();
    for (rate_index, group) in fixture.rates.iter().enumerate() {
        let (clock, _) = clock();
        clock.store(1_793_966_400_000, Ordering::Relaxed);
        let receiver = receiver(vec![stored_all()]);
        let mut settings = fixture_config(&receiver.endpoint, &clock, &format!("producer-sampling-{rate_index}"));
        settings.frames = false;
        settings.sample.clear();
        settings.sample.insert(fixture.operation.clone(), group.rate);
        let producer = Producer::new(settings).unwrap();
        let mut expected = Vec::new();
        for (case_index, case) in group.cases.iter().enumerate() {
            let event_id = format!("r{rate_index}-c{case_index}");
            if case.keep {
                expected.push(event_id.clone());
            }
            let mut event = OperationEvent::new(fixture.operation.clone(), case.outcome.clone(), 1);
            event.event_id = Some(event_id);
            event.error_code = case.error_code.clone();
            event.trace = Some(Trace { trace_id: case.trace_id.clone(), span_id: "00000000000000a1".to_owned(), parent_span_id: None, sampled: None });
            producer.record(event);
        }
        expected.sort();
        producer.flush().unwrap();
        let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
        let body = split(&request).1;
        assert_eq!(event_ids(&body), expected, "rate {}", group.rate);
        assert_eq!(producer.stats().dropped, 0);
        producer.shutdown().unwrap();
    }
}

#[derive(Debug, Deserialize)]
struct RootSamplingFlag {
    #[deser(rename = "traceFlags")]
    trace_flags: String,
    sampled: bool,
}

#[derive(Debug, Deserialize)]
struct RootSamplingCase {
    #[deser(rename = "traceId")]
    trace_id: String,
    #[deser(default)]
    sampled: Option<bool>,
    outcome: String,
    #[deser(default, rename = "errorCode")]
    error_code: Option<String>,
    keep: bool,
}

#[derive(Debug, Deserialize)]
struct RootSamplingRate {
    rate: f64,
    cases: Vec<RootSamplingCase>,
}

#[derive(Debug, Deserialize)]
struct RootSamplingFixture {
    operation: String,
    flags: Vec<RootSamplingFlag>,
    rates: Vec<RootSamplingRate>,
}

#[test]
fn the_roots_keep_decision_matches_the_shared_cross_language_vectors() {
    let fixture: RootSamplingFixture = deser_json::from_str(include_str!("../../../fixtures/observe-ingest/root-sampling.json")).unwrap();
    for flag in &fixture.flags {
        assert_eq!(trace_flags_sampled(&flag.trace_flags), flag.sampled, "{}", flag.trace_flags);
    }
    assert!(!trace_flags_sampled("1"));
    assert!(!trace_flags_sampled("zz"));
    assert_eq!(sampled_trace_flags(true), "01");
    assert_eq!(sampled_trace_flags(false), "00");
    for (rate_index, group) in fixture.rates.iter().enumerate() {
        let (clock, _) = clock();
        clock.store(1_793_966_400_000, Ordering::Relaxed);
        let receiver = receiver(vec![stored_all()]);
        let mut settings = fixture_config(&receiver.endpoint, &clock, &format!("producer-root-sampling-{rate_index}"));
        settings.frames = false;
        settings.sample.clear();
        settings.sample.insert(fixture.operation.clone(), group.rate);
        let producer = Producer::new(settings).unwrap();
        let mut expected = Vec::new();
        for (case_index, case) in group.cases.iter().enumerate() {
            let event_id = format!("r{rate_index}-c{case_index}");
            if case.keep {
                expected.push(event_id.clone());
            }
            let mut event = OperationEvent::new(fixture.operation.clone(), case.outcome.clone(), 1);
            event.event_id = Some(event_id);
            event.error_code = case.error_code.clone();
            event.trace = Some(Trace { trace_id: case.trace_id.clone(), span_id: "00000000000000a1".to_owned(), parent_span_id: None, sampled: case.sampled });
            producer.record(event);
        }
        expected.sort();
        producer.flush().unwrap();
        let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
        let body = split(&request).1;
        assert_eq!(event_ids(&body), expected, "rate {}", group.rate);
        assert!(!body.contains("\"sampled\":"), "the decision is never sent");
        producer.shutdown().unwrap();
    }
}

#[test]
fn an_operation_without_a_configured_rate_keeps_everything_whatever_the_root_decided() {
    let (clock, _) = clock();
    clock.store(1_793_966_400_000, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let mut settings = fixture_config(&receiver.endpoint, &clock, "producer-root-unlisted-1");
    settings.frames = false;
    settings.sample.clear();
    settings.sample.insert("other.operation".to_owned(), 0.1);
    let producer = Producer::new(settings).unwrap();
    let mut event = ok_event("note.save", 1);
    event.event_id = Some("unlisted".to_owned());
    event.trace = Some(Trace { trace_id: "0123456789abcdef0123456789abcdef".to_owned(), span_id: "0123456789abcdef".to_owned(), parent_span_id: None, sampled: Some(false) });
    producer.record(event);
    assert!(producer.sampled("note.save", "0123456789abcdef0123456789abcdef"));
    producer.flush().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(event_ids(&split(&request).1), vec!["unlisted".to_owned()]);
    producer.shutdown().unwrap();
}

fn kept_traces(body: &str) -> Vec<String> {
    let marker = "\"traceId\":\"";
    let mut ids = Vec::new();
    let mut rest = body;
    while let Some(index) = rest.find(marker) {
        let tail = &rest[index + marker.len()..];
        let end = tail.find('"').unwrap();
        ids.push(tail[..end].to_owned());
        rest = &tail[end..];
    }
    ids.sort();
    ids
}

fn drain_traces(receiver: &Receiver) -> Vec<String> {
    let mut ids = Vec::new();
    while let Ok(request) = receiver.request.recv_timeout(Duration::from_millis(200)) {
        ids.extend(kept_traces(&split(&request).1));
    }
    ids.sort();
    ids
}

#[test]
fn a_child_at_a_different_rate_keeps_exactly_the_traces_its_root_kept() {
    const ROUNDS: u128 = 5;
    const PER_ROUND: u128 = 200;
    for (rate_index, (root_rate, child_rate)) in [(1.0, 0.05), (0.05, 1.0), (0.01, 0.5), (0.5, 0.01), (0.1, 0.1)].into_iter().enumerate() {
        let (clock, _) = clock();
        clock.store(1_793_966_400_000, Ordering::Relaxed);
        let responses = || vec![stored_all(); 20];
        let root_receiver = receiver(responses());
        let child_receiver = receiver(responses());
        let mut root_settings = fixture_config(&root_receiver.endpoint, &clock, &format!("producer-root-{rate_index}"));
        root_settings.frames = false;
        root_settings.sample.clear();
        root_settings.sample.insert("http.get.order".to_owned(), root_rate);
        let mut child_settings = fixture_config(&child_receiver.endpoint, &clock, &format!("producer-child-{rate_index}"));
        child_settings.frames = false;
        child_settings.service = "store".to_owned();
        child_settings.sample.clear();
        child_settings.sample.insert("http.post.reserve".to_owned(), child_rate);
        let root = Producer::new(root_settings).unwrap();
        let child = Producer::new(child_settings).unwrap();
        for round in 0..ROUNDS {
            for n in round * PER_ROUND..(round + 1) * PER_ROUND {
                let trace_id = format!("{:032x}", (n + 1).wrapping_mul(0x9e37_79b9_7f4a_7c15_f39c_c060_5ced_c835));
                let root_span = format!("{:016x}", n + 1);
                let mut event = ok_event("http.get.order", 3);
                event.event_id = Some(format!("root-{n}"));
                event.trace = Some(Trace::new(trace_id.clone(), root_span.clone()));
                root.record(event);
                let outgoing = format_traceparent(&trace_id, &root_span, sampled_trace_flags(root.sampled("http.get.order", &trace_id))).unwrap();
                let parent = parse_traceparent(&outgoing).unwrap();
                let mut event = ok_event("http.post.reserve", 4);
                event.event_id = Some(format!("child-{n}"));
                event.trace = Some(Trace {
                    parent_span_id: Some(parent.parent_span_id),
                    sampled: Some(trace_flags_sampled(&parent.trace_flags)),
                    ..Trace::new(parent.trace_id, format!("{:015x}f", n + 1))
                });
                child.record(event);
            }
            root.flush().unwrap();
            child.flush().unwrap();
        }
        let root_kept = drain_traces(&root_receiver);
        let child_kept = drain_traces(&child_receiver);
        assert!(!root_kept.is_empty(), "root {root_rate}");
        assert_eq!(child_kept, root_kept, "root {root_rate}, child {child_rate}");
        root.shutdown().unwrap();
        child.shutdown().unwrap();
    }
}

#[test]
fn invalid_parent_span_ids_are_rejected_while_valid_ones_are_kept() {
    let (clock, _) = clock();
    clock.store(1_793_966_400_000, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let mut settings = fixture_config(&receiver.endpoint, &clock, "producer-parent-invalid-1");
    settings.frames = false;
    let producer = Producer::new(settings).unwrap();
    let trace = |parent: Option<&str>| Some(Trace {
        trace_id: "0123456789abcdef0123456789abcdef".to_owned(),
        span_id: "0123456789abcdef".to_owned(),
        parent_span_id: parent.map(str::to_owned),
        sampled: None,
    });
    for (event_id, parent) in [
        ("invalid-zero", Some("0000000000000000")),
        ("invalid-upper", Some("0123456789ABCDEF")),
        ("invalid-short", Some("0123456789abcde")),
        ("invalid-same", Some("0123456789abcdef")),
    ] {
        let mut event = ok_event("note.save", 1);
        event.event_id = Some(event_id.to_owned());
        event.trace = trace(parent);
        producer.record(event);
    }
    for (event_id, parent) in [("root", None), ("child", Some("fedcba9876543210"))] {
        let mut event = ok_event("note.save", 1);
        event.event_id = Some(event_id.to_owned());
        event.trace = trace(parent);
        producer.record(event);
    }
    producer.flush().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let body = split(&request).1;
    assert_eq!(event_ids(&body), vec!["child".to_owned(), "root".to_owned()]);
    assert!(body.contains(r#""parentSpanId":"fedcba9876543210""#));
    assert_eq!(producer.stats().dropped, 4);
    assert_eq!(producer.stats().last_error.as_deref(), Some("invalid_event"));
    producer.shutdown().unwrap();
}

#[test]
fn idle_producers_emit_an_empty_frame_for_each_five_minutes() {
    let (clock, _) = clock();
    clock.store(1_793_966_100_000, Ordering::Relaxed);
    let receiver = receiver(vec![
        stored_all(),
        stored_all(),
    ]);
    let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-idle-periodic-1")).unwrap();
    clock.store(1_793_966_700_000, Ordering::Relaxed);
    producer.flush().unwrap();
    let first = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let frames = parse_frames(&split(&first).1);
    assert_eq!(frames.iter().map(|frame| (frame.from_ms, frame.to_ms, frame.is_final)).collect::<Vec<_>>(), vec![
        (1_793_966_100_000, 1_793_966_400_000, false),
        (1_793_966_400_000, 1_793_966_700_000, false),
    ]);
    producer.shutdown().unwrap();
    let second = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let final_frames = parse_frames(&split(&second).1);
    assert_eq!(final_frames.len(), 1);
    assert!(final_frames[0].is_final);
    assert_eq!(final_frames[0].sequence, 3);
}

#[test]
fn a_clock_that_starts_at_1970_and_is_then_set_does_not_hold_up_record() {
    let (clock, _) = clock();
    let start = 60_000_u64;
    let set = 1_793_966_400_000_u64;
    clock.store(start, Ordering::Relaxed);
    let receiver = receiver(vec![stored_all()]);
    let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-clock-set-1")).unwrap();
    clock.store(set, Ordering::Relaxed);
    let before = Instant::now();
    producer.record(ok_event("note.save", 1));
    let held = before.elapsed();
    producer.shutdown().unwrap();
    let request = receiver.request.recv_timeout(Duration::from_secs(2)).unwrap();
    let frames = parse_frames(&split(&request).1);
    let last = (set - start).div_ceil(300_000);
    assert_eq!(frames.iter().map(|frame| frame.sequence).collect::<Vec<_>>(), (last - 13..=last + 1).collect::<Vec<_>>());
    assert!(frames[..13].iter().all(|frame| frame.to_ms == start + frame.sequence * 300_000));
    assert_eq!(frames[13].to_ms, set);
    assert!(frames[14].is_final);
    assert!(held < Duration::from_secs(1), "record took {held:?}");
}

#[test]
fn a_delivery_snapshot_never_comes_from_before_its_start_when_the_clock_is_set_back() {
    let now = 1_793_966_400_000_u64;
    let (clock, _) = clock();
    clock.store(now + 3000, Ordering::Relaxed);
    let ack = r#"{"accepted":1,"duplicate":0}"#;
    let receiver = receiver(vec![response("202 Accepted", ack), response("202 Accepted", ack)]);
    let mut config = config(&receiver.endpoint);
    let source = Arc::clone(&clock);
    config.now_ms = Some(Arc::new(move || source.load(Ordering::Relaxed)));
    let producer = Producer::new(config).unwrap();
    for at in [now, now + 4000] {
        clock.store(at, Ordering::Relaxed);
        producer.record(ok_event("note.save", 1));
        producer.flush().unwrap();
        let body = split(&receiver.request.recv_timeout(Duration::from_secs(2)).unwrap()).1;
        assert!(body.contains(&format!(r#""startedAtMs":{},"atMs":{at}"#, at.min(now + 3000))), "{body}");
    }
    producer.shutdown().unwrap();
}

#[test]
fn an_event_the_receiver_refuses_or_one_recorded_again_goes_apart_from_the_good_ones() {
    let now = 1_793_966_400_000_u64;
    let day = 86_400_000;
    for (id, at_ms) in [("good-1", now), ("too-old", now - 8 * day), ("in-the-future", now + 600_000)] {
        let (clock, _) = clock();
        clock.store(now, Ordering::Relaxed);
        let receiver = receiver(vec![response("202 Accepted", r#"{"accepted":3,"duplicate":0}"#), response("400 Bad Request", "{}"), response("202 Accepted", r#"{"accepted":1,"duplicate":0}"#)]);
        let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-apart-1")).unwrap();
        for good in ["good-0", "good-1"] {
            let mut event = ok_event("note.save", 1);
            event.event_id = Some(good.to_owned());
            producer.record(event);
        }
        let mut apart = ok_event("note.save", 1);
        apart.event_id = Some(id.to_owned());
        apart.at_ms = Some(at_ms);
        producer.record(apart);
        producer.shutdown().unwrap();
        let bodies = [(); 2].map(|()| split(&receiver.request.recv_timeout(Duration::from_secs(2)).unwrap()).1);
        assert_eq!(bodies.each_ref().map(|body| event_ids(body)), [vec!["good-0".to_owned(), "good-1".to_owned()], vec![id.to_owned()]]);
        assert_eq!(bodies.each_ref().map(|body| body.contains(r#""intervals":"#)), [true, false]);
        assert_eq!(producer.stats().dropped, 1);
    }
}

#[test]
fn a_frame_that_ends_too_far_in_the_future_goes_apart_from_events() {
    let now = 1_793_966_400_000_u64;
    let (clock, _) = clock();
    clock.store(now + 3_600_000, Ordering::Relaxed);
    let receiver = receiver(vec![response("400 Bad Request", "{}"), response("202 Accepted", r#"{"accepted":1,"duplicate":0}"#)]);
    let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-apart-2")).unwrap();
    clock.store(now, Ordering::Relaxed);
    producer.record(ok_event("note.save", 1));
    producer.shutdown().unwrap();
    let bodies = [(); 2].map(|()| split(&receiver.request.recv_timeout(Duration::from_secs(2)).unwrap()).1);
    assert_eq!(bodies.each_ref().map(|body| (event_ids(body).len(), body.contains(r#""intervals":"#))), [(0, true), (1, false)]);
    assert_eq!(producer.stats().dropped, 0);
}

#[test]
fn an_event_id_already_stored_with_other_content_costs_that_event_alone() {
    let now = 1_793_966_400_000_u64;
    let (clock, _) = clock();
    clock.store(now, Ordering::Relaxed);
    let conflict = || response("409 Conflict", "{}");
    // All; the frame; the events; two events; the one that conflicts; the one beside it; the last event.
    let receiver = receiver(vec![conflict(), stored_all(), conflict(), conflict(), conflict(), stored_all(), stored_all()]);
    let producer = Producer::new(fixture_config(&receiver.endpoint, &clock, "producer-conflict-1")).unwrap();
    for id in ["taken", "good-1", "good-2"] {
        let mut event = ok_event("note.save", 1);
        event.event_id = Some(id.to_owned());
        event.at_ms = Some(now);
        producer.record(event);
    }
    producer.shutdown().unwrap();
    let bodies = [(); 7].map(|()| split(&receiver.request.recv_timeout(Duration::from_secs(2)).unwrap()).1);
    assert_eq!(bodies.each_ref().map(|body| (event_ids(body).join(" "), body.contains(r#""intervals":"#))), [
        ("good-1 good-2 taken".to_owned(), true), (String::new(), true), ("good-1 good-2 taken".to_owned(), false), ("good-1 taken".to_owned(), false),
        ("taken".to_owned(), false), ("good-1".to_owned(), false), ("good-2".to_owned(), false),
    ]);
    let stats = producer.stats();
    assert_eq!((stats.sent, stats.dropped, stats.last_error.as_deref()), (3, 1, Some("http_409")));
}
