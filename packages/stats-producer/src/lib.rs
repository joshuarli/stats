mod backoff;
mod frames;
mod trace_context;
mod wire;

use backoff::backoff_delay;
use frames::{FrameAccumulator, SamplingState, SUCCESS_OUTCOME};
use h12tiny_client_sync::http::{header, HeaderValue, Method, Request, Uri};
use h12tiny_client_sync::{Client, ClientTlsConfigBuilder};
use std::collections::{BTreeMap, HashSet, VecDeque};
use std::fmt;
use std::io::{self, Read};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
pub use frames::trace_sampled;
pub use trace_context::{format_traceparent, parse_traceparent, sampled_trace_flags, trace_flags_sampled, TraceParent};
pub use wire::{MAX_BATCH_BYTES, MAX_EVENTS};
use wire::{decode_ack, encode_batch, WireBatch, WireDelivery, WireError, WireEvent, WireFrame, WireProducer, WireTrace, MAX_ACK_BYTES};

const MAX_DURATION_MS: u64 = 86_400_000;
const MAX_WORK_VALUE: u64 = 1_000_000_000_000;
const MAX_WORK_MEASUREMENTS: usize = 16;
/// The receiver takes times after now less the retention and up to the skew ahead of now.
const RETENTION_MS: u64 = 7 * 86_400_000;
const MAX_FUTURE_SKEW_MS: u64 = 300_000;
const CONTENT_TYPE: &str = "application/json";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Trace {
    pub trace_id: String,
    pub span_id: String,
    pub parent_span_id: Option<String>,
    /// The root's keep decision from an incoming traceparent (`trace_flags_sampled`); `None` where this service starts the trace, which then decides by its own rate. It is never sent.
    pub sampled: Option<bool>,
}

impl Trace {
    /// A trace span with no parent and no carried decision, as a service that starts the trace records it.
    pub fn new(trace_id: impl Into<String>, span_id: impl Into<String>) -> Self {
        Self { trace_id: trace_id.into(), span_id: span_id.into(), parent_span_id: None, sampled: None }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OperationEvent {
    pub operation: String,
    pub outcome: String,
    pub duration_ms: u64,
    pub work: BTreeMap<String, u64>,
    pub event_id: Option<String>,
    pub at_ms: Option<u64>,
    pub instance: Option<String>,
    pub host: Option<String>,
    pub trace: Option<Trace>,
    pub error_code: Option<String>,
}

impl OperationEvent {
    pub fn new(operation: impl Into<String>, outcome: impl Into<String>, duration_ms: u64) -> Self {
        Self {
            operation: operation.into(),
            outcome: outcome.into(),
            duration_ms,
            work: BTreeMap::new(),
            event_id: None,
            at_ms: None,
            instance: None,
            host: None,
            trace: None,
            error_code: None,
        }
    }
}

#[derive(Clone)]
pub struct ProducerConfig {
    pub endpoint: String,
    pub service: String,
    pub token: String,
    pub release: String,
    pub instance: Option<String>,
    pub host: Option<String>,
    pub queue_limit: usize,
    pub batch_size: usize,
    pub flush_interval: Duration,
    pub timeout: Duration,
    pub max_retries: u32,
    pub backoff_base: Duration,
    pub max_retry_after: Duration,
    pub producer_id: Option<String>,
    pub frames: bool,
    pub sample: BTreeMap<String, f64>,
    pub now_ms: Option<Arc<dyn Fn() -> u64 + Send + Sync>>,
}

impl fmt::Debug for ProducerConfig {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.debug_struct("ProducerConfig")
            .field("endpoint", &self.endpoint)
            .field("service", &self.service)
            .field("token", &"<redacted>")
            .field("release", &self.release)
            .field("instance", &self.instance)
            .field("host", &self.host)
            .field("queue_limit", &self.queue_limit)
            .field("batch_size", &self.batch_size)
            .field("flush_interval", &self.flush_interval)
            .field("timeout", &self.timeout)
            .field("max_retries", &self.max_retries)
            .field("backoff_base", &self.backoff_base)
            .field("max_retry_after", &self.max_retry_after)
            .field("producer_id", &self.producer_id)
            .field("frames", &self.frames)
            .field("sample", &self.sample)
            .field("now_ms", &self.now_ms.as_ref().map(|_| "<clock>"))
            .finish()
    }
}

impl Default for ProducerConfig {
    fn default() -> Self {
        Self {
            endpoint: String::new(),
            service: String::new(),
            token: String::new(),
            release: String::new(),
            instance: None,
            host: None,
            queue_limit: 256,
            batch_size: 64,
            flush_interval: Duration::from_secs(5),
            timeout: Duration::from_secs(5),
            max_retries: 5,
            backoff_base: Duration::from_millis(250),
            max_retry_after: Duration::from_secs(30),
            producer_id: None,
            frames: false,
            sample: BTreeMap::new(),
            now_ms: None,
        }
    }
}

impl ProducerConfig {
    pub fn new(endpoint: impl Into<String>, service: impl Into<String>, token: impl Into<String>, release: impl Into<String>) -> Self {
        Self {
            endpoint: endpoint.into(),
            service: service.into(),
            token: token.into(),
            release: release.into(),
            ..Self::default()
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProducerError {
    Config(String),
    Worker(String),
}

impl fmt::Display for ProducerError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Config(message) => write!(formatter, "configuration: {message}"),
            Self::Worker(message) => write!(formatter, "worker: {message}"),
        }
    }
}

impl std::error::Error for ProducerError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProducerStats {
    pub queued: usize,
    pub dropped: u64,
    pub sent: u64,
    pub duplicates: u64,
    pub batches: u64,
    pub retries: u64,
    pub last_error: Option<String>,
}

#[derive(Clone)]
struct Config {
    uri: Uri,
    service: String,
    release: String,
    instance: Option<String>,
    host: Option<String>,
    queue_limit: usize,
    batch_size: usize,
    flush_interval: Duration,
    timeout: Duration,
    max_retries: u32,
    backoff_base: Duration,
    max_retry_after: Duration,
    frames: bool,
    sample: BTreeMap<String, f64>,
}

struct QueuedEvent {
    event: WireEvent,
    size: usize,
}

struct State {
    success_queue: VecDeque<QueuedEvent>,
    failure_queue: VecDeque<QueuedEvent>,
    frame_queue: VecDeque<frames::BuiltFrame>,
    frames: FrameAccumulator,
    sampling: SamplingState,
    flush_deadline: Option<Instant>,
    sending: bool,
    shutdown: bool,
    flush_requested: bool,
}

impl State {
    fn queued_events(&self) -> usize {
        self.success_queue.len() + self.failure_queue.len()
    }

    fn roll_for_record(&mut self, now_ms: u64) {
        self.frames.advance_for_record(now_ms, &mut self.frame_queue);
    }

    fn roll_for_timer(&mut self, now_ms: u64) -> bool {
        self.frames.advance_for_timer(now_ms, &mut self.frame_queue)
    }

    fn finalize_frames(&mut self, now_ms: u64) {
        self.frames.finalize(now_ms, &mut self.frame_queue);
    }
}

struct Inner {
    config: Config,
    state: Mutex<State>,
    wake: Condvar,
    token: Mutex<String>,
    accepted: AtomicU64,
    producer_id: String,
    started_at_ms: u64,
    now_clock: Option<Arc<dyn Fn() -> u64 + Send + Sync>>,
    sampling_enabled: bool,
    dropped: AtomicU64,
    sent: AtomicU64,
    duplicates: AtomicU64,
    batches: AtomicU64,
    retries: AtomicU64,
    last_error: Mutex<Option<String>>,
    alive: AtomicBool,
    jitter: AtomicU64,
}

impl Inner {
    fn new(config: Config, token: String, producer_id: Option<String>, now_clock: Option<Arc<dyn Fn() -> u64 + Send + Sync>>) -> Self {
        let started_at_ms = now_clock.as_ref().map(|clock| clock()).unwrap_or_else(now_ms);
        let producer_id = producer_id.unwrap_or_else(default_event_id);
        let sampling_enabled = !config.sample.is_empty();
        let frames = FrameAccumulator::new(producer_id.clone(), started_at_ms);
        Self {
            config,
            state: Mutex::new(State {
                success_queue: VecDeque::new(),
                failure_queue: VecDeque::new(),
                frame_queue: VecDeque::new(),
                frames,
                sampling: SamplingState::default(),
                flush_deadline: None,
                sending: false,
                shutdown: false,
                flush_requested: false,
            }),
            wake: Condvar::new(),
            token: Mutex::new(token),
            accepted: AtomicU64::new(0),
            producer_id,
            started_at_ms,
            now_clock,
            sampling_enabled,
            dropped: AtomicU64::new(0),
            sent: AtomicU64::new(0),
            duplicates: AtomicU64::new(0),
            batches: AtomicU64::new(0),
            retries: AtomicU64::new(0),
            last_error: Mutex::new(None),
            alive: AtomicBool::new(true),
            jitter: AtomicU64::new(now_ms() | 1),
        }
    }

    fn now_ms(&self) -> u64 {
        self.now_clock.as_ref().map(|clock| clock()).unwrap_or_else(now_ms)
    }

    fn error(&self, message: impl Into<String>) {
        *self.last_error.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(message.into());
    }

    fn token(&self) -> String {
        self.token.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).clone()
    }

    fn next_jitter(&self) -> f64 {
        let mut value = self.jitter.fetch_add(0x9e37_79b9_7f4a_7c15, Ordering::Relaxed);
        value ^= value >> 30;
        value = value.wrapping_mul(0xbf58_476d_1ce4_e5b9);
        value ^= value >> 27;
        (value % 1000) as f64 / 1000.0
    }
}

pub struct Producer {
    inner: Option<Arc<Inner>>,
    worker: Mutex<Option<JoinHandle<()>>>,
}

impl Producer {
    pub fn new(config: ProducerConfig) -> Result<Self, ProducerError> {
        let endpoint = config.endpoint.trim();
        let service = config.service.trim();
        let token = config.token.trim();
        let release = config.release.trim();
        if endpoint.is_empty() || service.is_empty() || token.is_empty() || release.is_empty() {
            return Ok(Self::disabled());
        }
        if !valid_service(service) {
            return Err(ProducerError::Config("service must be 1-32 lowercase letters, digits, or hyphens, starting with a letter".to_owned()));
        }
        if !valid_release(release) {
            return Err(ProducerError::Config("release must be 1-64 letters, digits, or ._:+- starting with a letter or digit".to_owned()));
        }
        if let Some(instance) = &config.instance {
            if !valid_label(instance) {
                return Err(ProducerError::Config("instance must be 1-128 letters, digits, or ._:- starting with a letter or digit".to_owned()));
            }
        }
        if let Some(host) = &config.host {
            if !valid_label(host) {
                return Err(ProducerError::Config("host must be 1-128 letters, digits, or ._:- starting with a letter or digit".to_owned()));
            }
        }
        if let Some(producer_id) = &config.producer_id {
            if !valid_event_id(producer_id) {
                return Err(ProducerError::Config("producer_id must be 1-64 letters, digits, or ._:- starting with a letter or digit".to_owned()));
            }
        }
        let mut sample = BTreeMap::new();
        for (operation, rate) in &config.sample {
            if !valid_operation(operation) {
                return Err(ProducerError::Config("sample operation must be 1-64 letters, digits, or ._- starting with a lowercase letter".to_owned()));
            }
            if !rate.is_finite() || *rate < 0.0 || *rate > 1.0 {
                return Err(ProducerError::Config("sample rate must be between 0 and 1".to_owned()));
            }
            sample.insert(operation.clone(), *rate);
        }
        if config.queue_limit == 0 || config.queue_limit > 256 {
            return Err(ProducerError::Config("queue_limit must be 1-256".to_owned()));
        }
        if config.batch_size == 0 || config.batch_size > MAX_EVENTS {
            return Err(ProducerError::Config(format!("batch_size must be 1-{MAX_EVENTS}")));
        }
        if config.flush_interval.is_zero() {
            return Err(ProducerError::Config("flush_interval must be positive".to_owned()));
        }
        if config.timeout.is_zero() {
            return Err(ProducerError::Config("timeout must be positive".to_owned()));
        }
        if config.max_retries > 10 {
            return Err(ProducerError::Config("max_retries must be at most 10".to_owned()));
        }
        if config.backoff_base.is_zero() || config.max_retry_after.is_zero() {
            return Err(ProducerError::Config("backoff limits must be positive".to_owned()));
        }
        let uri: Uri = format!("{}/ingest/observe/v1/{}/batches", endpoint.trim_end_matches('/'), service)
            .parse()
            .map_err(|error| ProducerError::Config(format!("endpoint: {error}")))?;
        if !matches!(uri.scheme_str(), Some("http") | Some("https")) || uri.authority().is_none() {
            return Err(ProducerError::Config("endpoint must be a bare http or https origin".to_owned()));
        }
        let resolved = Config {
            uri,
            service: service.to_owned(),
            release: release.to_owned(),
            instance: config.instance.clone(),
            host: config.host.clone(),
            queue_limit: config.queue_limit,
            batch_size: config.batch_size,
            flush_interval: config.flush_interval,
            timeout: config.timeout,
            max_retries: config.max_retries,
            backoff_base: config.backoff_base,
            max_retry_after: config.max_retry_after,
            frames: config.frames,
            sample,
        };
        let inner = Arc::new(Inner::new(resolved, token.to_owned(), config.producer_id.clone(), config.now_ms.clone()));
        let worker = thread::Builder::new()
            .name("stats-producer".to_owned())
            .spawn({
                let inner = Arc::clone(&inner);
                move || run(inner)
            })
            .map_err(|error| ProducerError::Worker(format!("cannot start worker: {error}")))?;
        Ok(Self { inner: Some(inner), worker: Mutex::new(Some(worker)) })
    }

    fn disabled() -> Self {
        Self { inner: None, worker: Mutex::new(None) }
    }

    /// Whether this service, as the root of a trace, keeps success detail for `operation` at `trace_id`: its configured rate's decision, or true with none. Send it downstream with `sampled_trace_flags`.
    pub fn sampled(&self, operation: &str, trace_id: &str) -> bool {
        let Some(inner) = &self.inner else { return true };
        trace_sampled(trace_id, inner.config.sample.get(operation).copied().unwrap_or(1.0))
    }

    pub fn record(&self, event: OperationEvent) {
        let Some(inner) = &self.inner else { return };
        let now = inner.now_ms();
        let root_sampled = event.trace.as_ref().and_then(|trace| trace.sampled);
        let Some(mut wire) = normalize(event, &inner.config, now) else {
            inner.dropped.fetch_add(1, Ordering::Relaxed);
            {
                let mut state = inner.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                state.frames.totals.invalid += 1;
            }
            inner.error("invalid_event");
            return;
        };
        let size = {
            let mut sized = wire.clone();
            sized.delivery = Some(WireDelivery {
                id: inner.producer_id.clone(),
                sequence: u64::MAX,
                accepted: u64::MAX,
                dropped: u64::MAX,
                queued: inner.config.queue_limit as u64,
                started_at_ms: inner.started_at_ms,
                at_ms: u64::MAX,
                sampled_out: if inner.sampling_enabled { Some(u64::MAX) } else { None },
            });
            deser_json::to_string(&sized).map(|json| json.len()).unwrap_or(usize::MAX)
        };
        let mut state = inner.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if state.shutdown {
            state.frames.totals.events_dropped += 1;
            drop(state);
            inner.dropped.fetch_add(1, Ordering::Relaxed);
            inner.error("closed");
            return;
        }
        if inner.config.frames {
            state.roll_for_record(now);
        }
        let outcome_ok = wire.outcome == SUCCESS_OUTCOME;
        let error_code = wire.error.as_ref().map(|error| error.code.clone());
        let series_key = state.frames.add_operation(
            &wire.release, &wire.operation, &wire.outcome, error_code.as_deref(), wire.duration_ms, &wire.work, inner.config.frames,
        );
        let kept = if !inner.sampling_enabled {
            true
        } else if outcome_ok {
            let rate = inner.config.sample.get(&wire.operation).copied();
            let trace_id = wire.trace.as_ref().map(|trace| trace.trace_id.clone());
            state.sampling.keep_success(&wire.operation, trace_id.as_deref(), rate, root_sampled)
        } else {
            state.sampling.keep_failure(now, &wire.operation, error_code.as_deref())
        };
        let was_empty = state.queued_events() == 0;
        if !kept {
            state.frames.totals.sampled_out += 1;
        } else {
            state.frames.mark_kept(series_key.as_ref());
            let queue_limit = inner.config.queue_limit;
            let queue_full = if outcome_ok { state.success_queue.len() >= queue_limit } else { state.failure_queue.len() >= queue_limit };
            if queue_full {
                if outcome_ok { state.success_queue.pop_front(); } else { state.failure_queue.pop_front(); }
                state.frames.totals.events_dropped += 1;
            }
            let sequence = inner.accepted.fetch_add(1, Ordering::Relaxed) + 1;
            wire.delivery = Some(WireDelivery {
                id: inner.producer_id.clone(),
                sequence,
                accepted: sequence,
                dropped: 0,
                queued: 0,
                started_at_ms: inner.started_at_ms,
                at_ms: now,
                sampled_out: if inner.sampling_enabled { Some(state.frames.totals.sampled_out) } else { None },
            });
            let queued = QueuedEvent { event: wire, size };
            if outcome_ok { state.success_queue.push_back(queued); } else { state.failure_queue.push_back(queued); }
            if queue_full {
                inner.dropped.fetch_add(1, Ordering::Relaxed);
                inner.error("queue_overflow");
            }
            if was_empty && state.flush_deadline.is_none() {
                state.flush_deadline = Some(Instant::now() + inner.config.flush_interval);
            }
        }
        if inner.config.frames && !state.frame_queue.is_empty() && state.flush_deadline.is_none() {
            state.flush_deadline = Some(Instant::now() + inner.config.flush_interval);
        }
        inner.wake.notify_all();
    }

    pub fn flush(&self) -> Result<(), ProducerError> {
        let Some(inner) = &self.inner else { return Ok(()) };
        let mut state = inner.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if inner.config.frames && !state.frames.finalized {
            let now = inner.now_ms();
            let before = state.frames.next_sequence;
            let emitted = state.roll_for_timer(now);
            if emitted || state.frames.next_sequence != before {
                if state.flush_deadline.is_none() {
                    state.flush_deadline = Some(Instant::now());
                }
            }
        }
        state.flush_requested = true;
        inner.wake.notify_all();
        while state.queued_events() > 0 || !state.frame_queue.is_empty() || state.sending {
            state.flush_requested = true;
            inner.wake.notify_all();
            if !inner.alive.load(Ordering::Relaxed) {
                return Err(ProducerError::Worker("worker stopped".to_owned()));
            }
            let (next, timeout) = inner.wake.wait_timeout(state, Duration::from_millis(100)).map_err(|_| ProducerError::Worker("producer lock poisoned".to_owned()))?;
            state = next;
            if timeout.timed_out() && !inner.alive.load(Ordering::Relaxed) {
                return Err(ProducerError::Worker("worker stopped".to_owned()));
            }
        }
        state.flush_requested = false;
        Ok(())
    }

    pub fn shutdown(&self) -> Result<(), ProducerError> {
        let Some(inner) = &self.inner else { return Ok(()) };
        {
            let mut state = inner.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            state.shutdown = true;
            if inner.config.frames {
                let now = inner.now_ms();
                state.finalize_frames(now);
            }
            inner.wake.notify_all();
        }
        let flushed = self.flush();
        let handle = self.worker.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).take();
        let joined = match handle {
            Some(handle) => handle.join().map_err(|_| ProducerError::Worker("worker panicked".to_owned())),
            None => Ok(()),
        };
        flushed.and(joined)
    }

    /// Uses `token` from the next request on, without the line break or spaces around it. An empty one, as from a file that is just being written, changes nothing.
    pub fn replace_token(&self, token: String) -> bool {
        let Some(inner) = &self.inner else { return false };
        let token = token.trim();
        let mut current = inner.token.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if token.is_empty() || *current == token {
            return false;
        }
        *current = token.to_owned();
        true
    }

    pub fn stats(&self) -> ProducerStats {
        let Some(inner) = &self.inner else {
            return ProducerStats { queued: 0, dropped: 0, sent: 0, duplicates: 0, batches: 0, retries: 0, last_error: None };
        };
        let state = inner.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        ProducerStats {
            queued: state.queued_events(),
            dropped: inner.dropped.load(Ordering::Relaxed),
            sent: inner.sent.load(Ordering::Relaxed),
            duplicates: inner.duplicates.load(Ordering::Relaxed),
            batches: inner.batches.load(Ordering::Relaxed),
            retries: inner.retries.load(Ordering::Relaxed),
            last_error: inner.last_error.lock().unwrap_or_else(|poisoned| poisoned.into_inner()).clone(),
        }
    }
}

impl Drop for Producer {
    fn drop(&mut self) {
        let _ = self.shutdown();
    }
}

fn run(inner: Arc<Inner>) {
    let config = inner.config.clone();
    let client = match build_client(config.timeout) {
        Ok(client) => client,
        Err(error) => {
            inner.error(error);
            inner.alive.store(false, Ordering::Relaxed);
            inner.wake.notify_all();
            return;
        }
    };
    loop {
        let batch = {
            let mut state = inner.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            loop {
                if config.frames && !state.frames.finalized {
                    let now = inner.now_ms();
                    if let Some(deadline) = state.frames.next_timer_deadline_ms() {
                        if now >= deadline {
                            let before = state.frames.next_sequence;
                            let emitted = state.roll_for_timer(now);
                            if emitted || state.frames.next_sequence != before {
                                state.flush_deadline = Some(Instant::now());
                            }
                        }
                    }
                }
                let total_events = state.queued_events();
                let has_frames = !state.frame_queue.is_empty();
                if state.shutdown && total_events == 0 && !has_frames {
                    inner.alive.store(false, Ordering::Relaxed);
                    inner.wake.notify_all();
                    return;
                }
                if total_events == 0 && !has_frames {
                    state.flush_deadline = None;
                }
                let deadline_due = state.flush_deadline.is_some_and(|deadline| deadline <= Instant::now());
                let events_ready = total_events > 0 && (total_events >= config.batch_size || state.flush_requested || state.shutdown || deadline_due);
                let frames_ready = has_frames && (state.flush_requested || state.shutdown || deadline_due);
                if events_ready || frames_ready {
                    state.sending = true;
                    state.flush_requested = false;
                    break take_batch(&mut state, &inner);
                }
                let mut wait_until: Option<Instant> = state.flush_deadline;
                if config.frames && !state.frames.finalized {
                    if let Some(deadline_ms) = state.frames.next_timer_deadline_ms() {
                        let now = inner.now_ms();
                        let delay = Duration::from_millis(deadline_ms.saturating_sub(now));
                        let frame_instant = Instant::now() + delay;
                        wait_until = Some(wait_until.map_or(frame_instant, |current| current.min(frame_instant)));
                    }
                }
                match wait_until {
                    Some(until) => {
                        let remaining = until.saturating_duration_since(Instant::now());
                        if remaining.is_zero() {
                            thread::yield_now();
                            continue;
                        }
                        let (next, _) = inner.wake.wait_timeout(state, remaining).unwrap_or_else(|poisoned| poisoned.into_inner());
                        state = next;
                    }
                    None => {
                        state = inner.wake.wait(state).unwrap_or_else(|poisoned| poisoned.into_inner());
                    }
                }
            }
        };
        if !batch.events.is_empty() || batch.intervals.as_ref().is_some_and(|frames| !frames.is_empty()) {
            let mut parts = vec![batch];
            while let Some(mut batch) = parts.pop() {
                let Err(error) = send_batch(&client, &inner, &config, &batch) else { continue };
                if error == "http_409" {
                    if let Some(rest) = split_batch(&mut batch) {
                        parts.extend([rest, batch]);
                        continue;
                    }
                }
                let event_count = batch.events.len() as u64;
                inner.dropped.fetch_add(event_count, Ordering::Relaxed);
                if event_count > 0 {
                    let mut state = inner.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                    state.frames.totals.events_dropped += event_count;
                }
                inner.error(error);
            }
        }
        let mut state = inner.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        state.sending = false;
        inner.wake.notify_all();
    }
}

/// The receiver refuses a whole batch for one time outside its window or one event id that appears twice. So what it would refuse never shares a
/// batch with what it takes, and an event recorded again waits for the next batch, where it counts as a duplicate.
fn take_batch(state: &mut State, inner: &Inner) -> WireBatch {
    let mut events: Vec<WireEvent> = Vec::new();
    let mut frames: Vec<WireFrame> = Vec::new();
    let mut event_ids = HashSet::new();
    let at_ms = inner.now_ms();
    let latest_ms = at_ms.saturating_add(MAX_FUTURE_SKEW_MS);
    let timely = |ms: u64| ms > at_ms.saturating_sub(RETENTION_MS) && ms <= latest_ms;
    let mut batch_timely = None;
    let mut shares = |item_timely: bool| *batch_timely.get_or_insert(item_timely) == item_timely;
    let mut size: usize = 13 + WireProducer::body_bytes(); // {"events":[]} and the producer field
    if inner.config.frames {
        while let Some(front) = state.frame_queue.front() {
            let added = front.size.saturating_add(if frames.is_empty() { 15 } else { 1 });
            if size.saturating_add(added) > MAX_BATCH_BYTES {
                if frames.is_empty() {
                    state.frame_queue.pop_front();
                    continue;
                }
                break;
            }
            if !shares(timely(front.frame.to_ms) && inner.started_at_ms <= latest_ms) {
                break;
            }
            size += added;
            frames.push(state.frame_queue.pop_front().unwrap().frame);
        }
    }
    while events.len() < inner.config.batch_size {
        let pick_success = {
            let success = state.success_queue.front();
            let failure = state.failure_queue.front();
            match (success, failure) {
                (Some(success), Some(failure)) => {
                    let success_sequence = success.event.delivery.as_ref().map_or(0, |delivery| delivery.sequence);
                    let failure_sequence = failure.event.delivery.as_ref().map_or(0, |delivery| delivery.sequence);
                    success_sequence <= failure_sequence
                }
                (Some(_), None) => true,
                (None, Some(_)) => false,
                (None, None) => break,
            }
        };
        let front = if pick_success { state.success_queue.front().unwrap() } else { state.failure_queue.front().unwrap() };
        let added = front.size.saturating_add(usize::from(!events.is_empty()));
        if size.saturating_add(added) > MAX_BATCH_BYTES {
            if events.is_empty() && frames.is_empty() {
                if pick_success { state.success_queue.pop_front(); } else { state.failure_queue.pop_front(); }
                inner.dropped.fetch_add(1, Ordering::Relaxed);
                state.frames.totals.events_dropped += 1;
                inner.error("event_too_large");
                continue;
            }
            break;
        }
        if !shares(timely(front.event.at_ms)) || !event_ids.insert(front.event.event_id.clone()) {
            break;
        }
        size += added;
        let queued = if pick_success { state.success_queue.pop_front() } else { state.failure_queue.pop_front() }.unwrap();
        events.push(queued.event);
    }
    if state.queued_events() == 0 && state.frame_queue.is_empty() {
        state.flush_deadline = None;
    }
    let queued = state.queued_events() as u64;
    let accepted = inner.accepted.load(Ordering::Relaxed);
    let dropped = inner.dropped.load(Ordering::Relaxed);
    let sampled_out = state.frames.totals.sampled_out;
    for event in &mut events {
        if let Some(delivery) = &mut event.delivery {
            delivery.accepted = accepted;
            delivery.dropped = dropped;
            delivery.queued = queued;
            // The receiver refuses a snapshot from before its own start, which a clock set back would give; the lifetime then began no later than now.
            delivery.started_at_ms = inner.started_at_ms.min(at_ms);
            delivery.at_ms = at_ms;
            delivery.sampled_out = if inner.sampling_enabled { Some(sampled_out) } else { None };
        }
    }
    WireBatch { events, intervals: if frames.is_empty() { None } else { Some(frames) }, producer: Some(WireProducer::current()) }
}

/// A conflict stores nothing of its batch and does not say which item it was, so the batch goes out again in two parts until that item is alone.
fn split_batch(batch: &mut WireBatch) -> Option<WireBatch> {
    let frames = batch.intervals.as_ref().map_or(0, Vec::len);
    if batch.events.len() + frames < 2 {
        return None;
    }
    let (events_kept, frames_kept) = if batch.events.is_empty() || frames == 0 { (batch.events.len().div_ceil(2), frames.div_ceil(2)) } else { (0, frames) };
    let intervals = batch.intervals.as_mut().map(|frames| frames.split_off(frames_kept)).filter(|frames| !frames.is_empty());
    Some(WireBatch { events: batch.events.split_off(events_kept), intervals, producer: batch.producer.clone() })
}

fn send_batch(client: &Client, inner: &Inner, config: &Config, batch: &WireBatch) -> Result<(), String> {
    let body = encode_batch(batch)?;
    let sent = (batch.events.len() + batch.intervals.as_ref().map_or(0, Vec::len)) as u64;
    for attempt in 0..=config.max_retries {
        let used = inner.token();
        let mut authorization = HeaderValue::try_from(format!("Bearer {used}")).map_err(|_| "token is not a header value".to_owned())?;
        authorization.set_sensitive(true);
        let request = Request::builder()
            .method(Method::POST)
            .uri(config.uri.clone())
            .header(header::AUTHORIZATION, authorization)
            .header(header::CONTENT_TYPE, CONTENT_TYPE)
            .header(header::USER_AGENT, concat!("stats-producer/", env!("CARGO_PKG_VERSION")))
            .body(body.clone())
            .map_err(|error| format!("bad request: {error}"))?;
        let started = Instant::now();
        let mut response = match client.request_with_timeout(request, Some(config.timeout)) {
            Ok(response) => response,
            Err(_) => {
                if attempt == config.max_retries {
                    return Err("timeout_or_network".to_owned());
                }
                inner.retries.fetch_add(1, Ordering::Relaxed);
                thread::sleep(backoff_delay(attempt, config.backoff_base, inner.next_jitter(), config.max_retry_after));
                continue;
            }
        };
        let status = response.status().as_u16();
        if (200..=299).contains(&status) {
            let body = read_bounded(response.body_mut(), started + config.timeout, MAX_ACK_BYTES).unwrap_or_default();
            if let Some(ack) = decode_ack(&body).filter(|ack| ack.accepted.checked_add(ack.duplicate) == Some(sent)) {
                inner.sent.fetch_add(ack.accepted, Ordering::Relaxed);
                inner.duplicates.fetch_add(ack.duplicate, Ordering::Relaxed);
                inner.batches.fetch_add(1, Ordering::Relaxed);
                return Ok(());
            }
            if attempt == config.max_retries {
                return Err("malformed_response".to_owned());
            }
            inner.retries.fetch_add(1, Ordering::Relaxed);
            thread::sleep(backoff_delay(attempt, config.backoff_base, inner.next_jitter(), config.max_retry_after));
            continue;
        }
        if status == 401 || status == 403 {
            if inner.token() != used && attempt < config.max_retries {
                inner.retries.fetch_add(1, Ordering::Relaxed);
                continue;
            }
            return Err(format!("http_{status}"));
        }
        if status == 408 || status == 425 || status == 429 || status >= 500 {
            if attempt == config.max_retries {
                return Err(format!("http_{status}"));
            }
            let retry_after = header_text(&response, header::RETRY_AFTER).and_then(|text| text.parse::<u64>().ok()).map(Duration::from_secs);
            let delay = retry_after.map_or_else(|| backoff_delay(attempt, config.backoff_base, inner.next_jitter(), config.max_retry_after), |delay| delay.min(config.max_retry_after));
            inner.retries.fetch_add(1, Ordering::Relaxed);
            thread::sleep(delay);
            continue;
        }
        return Err(format!("http_{status}"));
    }
    Err("retry_exhausted".to_owned())
}

fn build_client(timeout: Duration) -> Result<Client, String> {
    let tls = ClientTlsConfigBuilder::new().build().map_err(|error| format!("system trust roots: {error}"))?;
    let builder = Client::builder().connect_timeout(timeout).map_err(|error| format!("client: {error}"))?;
    Ok(builder.tls_config(tls).build())
}

fn header_text(response: &h12tiny_client_sync::http::Response<h12tiny_client_sync::ResponseBody>, name: header::HeaderName) -> Option<&str> {
    response.headers().get(name).and_then(|value| value.to_str().ok())
}

fn read_bounded(body: &mut h12tiny_client_sync::ResponseBody, deadline: Instant, limit: usize) -> io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    let mut chunk = [0_u8; 4096];
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(io::Error::new(io::ErrorKind::TimedOut, "deadline reached"));
        }
        body.set_read_timeout(Some(remaining))?;
        let read = body.read(&mut chunk)?;
        if read == 0 {
            return Ok(bytes);
        }
        if bytes.len() + read > limit {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "response exceeded its limit"));
        }
        bytes.extend_from_slice(&chunk[..read]);
    }
}

fn normalize(event: OperationEvent, config: &Config, now_ms: u64) -> Option<WireEvent> {
    let event_id = event.event_id.unwrap_or_else(default_event_id);
    let at_ms = event.at_ms.unwrap_or(now_ms);
    if !valid_event_id(&event_id) || !valid_operation(&event.operation) || !valid_outcome(&event.outcome) {
        return None;
    }
    if at_ms == 0 || event.duration_ms > MAX_DURATION_MS {
        return None;
    }
    if event.work.len() > MAX_WORK_MEASUREMENTS || event.work.iter().any(|(key, value)| !valid_work_key(key) || *value > MAX_WORK_VALUE) {
        return None;
    }
    let instance = event.instance.or_else(|| config.instance.clone());
    if instance.as_deref().is_some_and(|text| !valid_label(text)) {
        return None;
    }
    let host = event.host.or_else(|| config.host.clone());
    if host.as_deref().is_some_and(|text| !valid_label(text)) {
        return None;
    }
    let trace = event.trace.map(|trace| WireTrace { trace_id: trace.trace_id, span_id: trace.span_id, parent_span_id: trace.parent_span_id });
    if trace.as_ref().is_some_and(|trace| !valid_trace(trace)) {
        return None;
    }
    let error = event.error_code.map(|code| WireError { code });
    if error.as_ref().is_some_and(|error| !valid_error_code(&error.code) || event.outcome == SUCCESS_OUTCOME) {
        return None;
    }
    Some(WireEvent {
        delivery: None,
        schema_version: 1,
        event_id,
        at_ms,
        operation: event.operation,
        outcome: event.outcome,
        duration_ms: event.duration_ms,
        work: event.work,
        release: config.release.clone(),
        service: config.service.clone(),
        instance,
        host,
        trace,
        error,
    })
}

fn valid_service(text: &str) -> bool {
    token(text, 32, u8::is_ascii_lowercase, |byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
}

fn valid_event_id(text: &str) -> bool {
    token(text, 64, u8::is_ascii_alphanumeric, |byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'-'))
}

fn valid_operation(text: &str) -> bool {
    token(text, 64, u8::is_ascii_lowercase, |byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
}

fn valid_outcome(text: &str) -> bool {
    token(text, 32, u8::is_ascii_lowercase, |byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'_' | b'-'))
}

fn valid_release(text: &str) -> bool {
    token(text, 64, u8::is_ascii_alphanumeric, |byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'+' | b'-'))
}

fn valid_label(text: &str) -> bool {
    token(text, 128, u8::is_ascii_alphanumeric, |byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'-'))
}

fn valid_work_key(text: &str) -> bool {
    token(text, 32, u8::is_ascii_lowercase, |byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_')
}

fn valid_error_code(text: &str) -> bool {
    token(text, 64, u8::is_ascii_lowercase, |byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || matches!(byte, b'_' | b'.' | b'-'))
}

fn valid_trace(trace: &WireTrace) -> bool {
    let parent = trace
        .parent_span_id
        .as_deref()
        .is_none_or(|parent| parent != trace.span_id && hex_id(parent, 16));
    hex_id(&trace.trace_id, 32) && hex_id(&trace.span_id, 16) && parent
}

fn hex_id(text: &str, width: usize) -> bool {
    text.len() == width && text.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)) && text.bytes().any(|byte| byte != b'0')
}

fn token(text: &str, max: usize, first: impl Fn(&u8) -> bool, rest: impl Fn(u8) -> bool) -> bool {
    let bytes = text.as_bytes();
    !bytes.is_empty() && bytes.len() <= max && first(&bytes[0]) && bytes[1..].iter().copied().all(rest)
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|elapsed| elapsed.as_millis() as u64).unwrap_or(0)
}

fn default_event_id() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|elapsed| elapsed.as_nanos()).unwrap_or(0);
    format!("{:x}-{:x}-{:x}", nanos, COUNTER.fetch_add(1, Ordering::Relaxed), std::process::id())
}
