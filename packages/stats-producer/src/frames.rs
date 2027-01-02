use crate::wire::{WireFrame, WireFrameOverflow, WireFrameProducer, WireFrameSeries, WireFrameTotals};
use std::collections::{BTreeMap, VecDeque};

pub const FRAME_MINUTE_MS: u64 = 60_000;
pub const FRAME_IDLE_MS: u64 = 5 * FRAME_MINUTE_MS;
pub const MAX_FRAME_SERIES: usize = 32;
pub const MAX_FRAME_SERIES_BYTES: usize = 48 * 1024;
pub const FRAME_QUEUE_LIMIT: usize = 15;
pub const SUCCESS_OUTCOME: &str = "ok";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct FrameTotals {
    pub recorded: u64,
    pub failed: u64,
    pub invalid: u64,
    pub sampled_out: u64,
    pub events_dropped: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct SeriesKey {
    pub release: String,
    pub operation: String,
    pub outcome: String,
    pub error_code: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct SeriesAccumulator {
    pub count: u64,
    pub kept: u64,
    pub duration_ms_sum: u64,
    pub duration_ms_max: u64,
    pub buckets: BTreeMap<u8, u64>,
    pub work: BTreeMap<String, (u64, u64)>,
}

#[derive(Debug, Clone)]
pub struct BuiltFrame {
    pub frame: WireFrame,
    pub size: usize,
}

/// `log4/1`: exact integer milliseconds below 8, then four equal buckets per power of two.
pub fn histogram_bucket(ms: u64) -> u8 {
    if ms < 8 {
        return ms as u8;
    }
    let power = 63 - ms.leading_zeros();
    let width = 1_u64 << (power - 2);
    let bucket = 8 + 4 * u64::from(power - 3) + (ms - (1_u64 << power)) / width;
    bucket as u8
}

pub struct FrameAccumulator {
    pub producer_id: String,
    pub started_at_ms: u64,
    pub totals: FrameTotals,
    pub from_ms: u64,
    pub next_sequence: u64,
    pub series: BTreeMap<SeriesKey, SeriesAccumulator>,
    pub finalized: bool,
}

impl FrameAccumulator {
    pub fn new(producer_id: String, started_at_ms: u64) -> Self {
        Self {
            producer_id,
            started_at_ms,
            totals: FrameTotals::default(),
            from_ms: started_at_ms,
            next_sequence: 1,
            series: BTreeMap::new(),
            finalized: false,
        }
    }

    pub fn add_operation(
        &mut self,
        release: &str,
        operation: &str,
        outcome: &str,
        error_code: Option<&str>,
        duration_ms: u64,
        work: &BTreeMap<String, u64>,
        frames_enabled: bool,
    ) -> Option<SeriesKey> {
        self.totals.recorded += 1;
        if outcome != SUCCESS_OUTCOME {
            self.totals.failed += 1;
        }
        if !frames_enabled {
            return None;
        }
        let key = SeriesKey { release: release.to_owned(), operation: operation.to_owned(), outcome: outcome.to_owned(), error_code: error_code.map(str::to_owned) };
        let entry = self.series.entry(key.clone()).or_default();
        entry.count += 1;
        entry.duration_ms_sum += duration_ms;
        entry.duration_ms_max = entry.duration_ms_max.max(duration_ms);
        *entry.buckets.entry(histogram_bucket(duration_ms)).or_insert(0) += 1;
        for (name, value) in work {
            let current = entry.work.entry(name.clone()).or_insert((0, 0));
            current.0 += 1;
            current.1 += *value;
        }
        Some(key)
    }

    pub fn mark_kept(&mut self, key: Option<&SeriesKey>) {
        if let Some(key) = key {
            if let Some(entry) = self.series.get_mut(key) {
                entry.kept += 1;
            }
        }
    }

    fn emit(&mut self, to_ms: u64, is_final: bool, queue: &mut VecDeque<BuiltFrame>) {
        let to_ms = if to_ms > self.from_ms { to_ms } else { self.from_ms + 1 };
        let frame = self.build_wire_frame(to_ms, is_final);
        let size = deser_json::to_string(&frame).map(|text| text.len()).unwrap_or(usize::MAX);
        if queue.len() >= FRAME_QUEUE_LIMIT {
            queue.pop_front();
        }
        queue.push_back(BuiltFrame { frame, size });
        self.series.clear();
        self.from_ms = to_ms;
        self.next_sequence += 1;
    }

    fn build_wire_frame(&self, to_ms: u64, is_final: bool) -> WireFrame {
        let mut included = Vec::new();
        let mut encoded_series_bytes = 2_usize;
        let mut overflow = WireFrameOverflow { series: 0, count: 0, failed: 0 };
        for (key, entry) in &self.series {
            let buckets: Vec<Vec<u64>> = entry.buckets.iter().filter(|(_, count)| **count > 0).map(|(bucket, count)| vec![u64::from(*bucket), *count]).collect();
            let work: BTreeMap<String, Vec<u64>> = entry.work.iter().map(|(name, (present, total))| (name.clone(), vec![*present, *total])).collect();
            let series = WireFrameSeries {
                release: key.release.clone(),
                operation: key.operation.clone(),
                outcome: key.outcome.clone(),
                error_code: key.error_code.clone(),
                count: entry.count,
                kept: entry.kept,
                duration_ms_sum: entry.duration_ms_sum,
                duration_ms_max: entry.duration_ms_max,
                buckets,
                work,
            };
            if included.len() < MAX_FRAME_SERIES {
                let entry_bytes = deser_json::to_string(&series).map(|text| text.len()).unwrap_or(usize::MAX);
                let next_bytes = encoded_series_bytes.saturating_add(entry_bytes).saturating_add(usize::from(!included.is_empty()));
                if next_bytes <= MAX_FRAME_SERIES_BYTES {
                    encoded_series_bytes = next_bytes;
                    included.push(series);
                    continue;
                }
            }
            overflow.series += 1;
            overflow.count += entry.count;
            if key.outcome != SUCCESS_OUTCOME {
                overflow.failed += entry.count;
            }
        }
        WireFrame {
            schema_version: 1,
            producer: WireFrameProducer { id: self.producer_id.clone(), started_at_ms: self.started_at_ms },
            sequence: self.next_sequence,
            from_ms: self.from_ms,
            to_ms,
            is_final,
            totals: WireFrameTotals {
                recorded: self.totals.recorded,
                failed: self.totals.failed,
                invalid: self.totals.invalid,
                sampled_out: self.totals.sampled_out,
                events_dropped: self.totals.events_dropped,
            },
            series: included,
            overflow,
        }
    }

    /// Fills idle time with empty frames while at least `least_ms` is left before `target_ms`. Only frames the queue can still hold are built:
    /// when a clock that started at 1970 is set, the others are millions, and each would be dropped for a later one.
    fn fill_idle(&mut self, target_ms: u64, least_ms: u64, queue: &mut VecDeque<BuiltFrame>) -> bool {
        let skipped = (target_ms.saturating_sub(self.from_ms) / FRAME_IDLE_MS).saturating_sub(FRAME_QUEUE_LIMIT as u64 + 1);
        self.next_sequence += skipped;
        self.from_ms += skipped * FRAME_IDLE_MS;
        let mut emitted = false;
        while target_ms.saturating_sub(self.from_ms) >= least_ms {
            self.emit(self.from_ms + FRAME_IDLE_MS, false, queue);
            emitted = true;
        }
        emitted
    }

    pub fn advance_for_record(&mut self, now_ms: u64, queue: &mut VecDeque<BuiltFrame>) {
        if self.finalized {
            return;
        }
        if !self.series.is_empty() {
            let minute_end = minute_end_of(self.from_ms);
            if now_ms >= minute_end {
                self.emit(minute_end, false, queue);
            } else {
                return;
            }
        }
        let target = minute_start_of(now_ms);
        if target > self.from_ms {
            self.fill_idle(target, FRAME_IDLE_MS + 1, queue);
            if target > self.from_ms {
                self.emit(target, false, queue);
            }
        }
    }

    pub fn advance_for_timer(&mut self, now_ms: u64, queue: &mut VecDeque<BuiltFrame>) -> bool {
        if self.finalized {
            return false;
        }
        let mut emitted = false;
        if !self.series.is_empty() {
            let minute_end = minute_end_of(self.from_ms);
            if now_ms >= minute_end {
                self.emit(minute_end, false, queue);
                emitted = true;
            } else {
                return false;
            }
        }
        self.fill_idle(now_ms, FRAME_IDLE_MS, queue) || emitted
    }

    pub fn finalize(&mut self, now_ms: u64, queue: &mut VecDeque<BuiltFrame>) {
        if self.finalized {
            return;
        }
        self.finalized = true;
        if !self.series.is_empty() {
            let minute_end = minute_end_of(self.from_ms);
            if now_ms <= minute_end {
                let to = now_ms.max(self.from_ms + 1);
                self.emit(to, true, queue);
                return;
            }
            self.emit(minute_end, false, queue);
        }
        if now_ms <= self.from_ms {
            self.emit(self.from_ms + 1, true, queue);
            return;
        }
        self.fill_idle(now_ms, FRAME_IDLE_MS + 1, queue);
        self.emit(now_ms, true, queue);
    }

    pub fn next_timer_deadline_ms(&self) -> Option<u64> {
        if self.finalized {
            return None;
        }
        if self.series.is_empty() {
            Some(self.from_ms + FRAME_IDLE_MS)
        } else {
            Some(minute_end_of(self.from_ms))
        }
    }
}

pub fn minute_start_of(ms: u64) -> u64 {
    ms / FRAME_MINUTE_MS * FRAME_MINUTE_MS
}

pub fn minute_end_of(ms: u64) -> u64 {
    minute_start_of(ms) + FRAME_MINUTE_MS
}

#[derive(Debug, Default)]
pub struct SamplingState {
    success_seen: BTreeMap<String, u64>,
    failure_minute: Option<u64>,
    failure_seen: BTreeMap<(String, String), u64>,
}

impl SamplingState {
    pub fn keep_success(&mut self, operation: &str, trace_id: Option<&str>, configured: Option<f64>, root_sampled: Option<bool>) -> bool {
        if let (Some(_), Some(sampled)) = (configured, root_sampled) {
            return sampled;
        }
        let rate = configured.unwrap_or(1.0);
        if rate >= 1.0 {
            return true;
        }
        if rate <= 0.0 {
            return false;
        }
        if let Some(trace_id) = trace_id {
            return trace_sampled(trace_id, rate);
        }
        let every = (1.0 / rate).round().max(1.0);
        let every = if every.is_finite() && every < u64::MAX as f64 { every as u64 } else { u64::MAX };
        let seen = self.success_seen.entry(operation.to_owned()).or_insert(0);
        *seen += 1;
        *seen % every == 0
    }

    pub fn keep_failure(&mut self, now_ms: u64, operation: &str, error_code: Option<&str>) -> bool {
        let minute = now_ms / FRAME_MINUTE_MS;
        if self.failure_minute != Some(minute) {
            self.failure_minute = Some(minute);
            self.failure_seen.clear();
        }
        let key = (operation.to_owned(), error_code.unwrap_or("").to_owned());
        let seen = self.failure_seen.entry(key).or_insert(0);
        *seen += 1;
        if *seen <= 5 {
            return true;
        }
        (*seen - 5) % 100 == 0
    }
}

/// Whether a success with this trace ID is kept at `rate`: the decision the producer makes, so a caller can give a related event the same fate.
pub fn trace_sampled(trace_id: &str, rate: f64) -> bool {
    if rate >= 1.0 {
        return true;
    }
    if rate <= 0.0 {
        return false;
    }
    trace_fraction(trace_id) < rate
}

fn trace_fraction(trace_id: &str) -> f64 {
    let mut hash: u32 = 2_166_136_261;
    for byte in trace_id.bytes() {
        hash ^= u32::from(byte);
        hash = hash.wrapping_mul(16_777_619);
    }
    f64::from(hash) / 4_294_967_296.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn histogram_edges_match_log4_1() {
        assert_eq!(histogram_bucket(0), 0);
        assert_eq!(histogram_bucket(7), 7);
        assert_eq!(histogram_bucket(8), 8);
        assert_eq!(histogram_bucket(9), 8);
        assert_eq!(histogram_bucket(10), 9);
        assert_eq!(histogram_bucket(15), 11);
        assert_eq!(histogram_bucket(16), 12);
        assert_eq!(histogram_bucket(31), 15);
        assert_eq!(histogram_bucket(32), 16);
        assert_eq!(histogram_bucket(63), 19);
        assert_eq!(histogram_bucket(64), 20);
        assert_eq!(histogram_bucket(86_400_000), 101);
    }
}
