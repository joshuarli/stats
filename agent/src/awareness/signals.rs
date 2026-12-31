//! Readings that help explain a run but do not prove a fault. They are shown on request and are
//! never sent as warnings.

use super::model::{PressureLevel, ProcessKey, Signal, SignalKind};
use std::collections::HashMap;

const MINUTE_MS: u64 = 60_000;

/// One live process as the last scan saw it.
pub struct Member {
    pub key: ProcessKey,
    pub cpu_percent: Option<u32>,
    pub memory: Option<u64>,
    pub root: Option<ProcessKey>,
    pub root_exited: bool,
}

struct Reading {
    since: u64,
    last: u64,
    observed: Option<u64>,
}

struct SwapWindow {
    started: u64,
    start_bytes: u64,
}

pub struct Signals {
    processors: u64,
    gap_reset_ms: u64,
    last_scan: Option<u64>,
    readings: HashMap<(ProcessKey, SignalKind), Reading>,
    swap_window: Option<SwapWindow>,
    swap: Option<Reading>,
}

impl SignalKind {
    /// How long the condition must hold before it is shown.
    fn hold_ms(self) -> u64 {
        match self {
            Self::SustainedCpu => 5 * MINUTE_MS,
            Self::HeavyRun | Self::CrowdedRun | Self::OutlivedRun => MINUTE_MS,
            Self::SwapChurn | Self::DeadlineExceeded => 0,
        }
    }
}

impl Signals {
    pub fn new(processors: u64, gap_reset_ms: u64) -> Self {
        Self { processors, gap_reset_ms, last_scan: None, readings: HashMap::new(), swap_window: None, swap: None }
    }

    pub fn observe_processes(&mut self, now: u64, total_memory: Option<u64>, members: &[Member]) {
        let mut current: HashMap<(ProcessKey, SignalKind), Option<u64>> = HashMap::new();
        let mut runs: HashMap<ProcessKey, (u64, u64)> = HashMap::new();
        for member in members {
            if let Some(percent) = member.cpu_percent.filter(|percent| *percent >= 90) {
                current.insert((member.key, SignalKind::SustainedCpu), Some(u64::from(percent)));
            }
            if member.root_exited {
                current.insert((member.key, SignalKind::OutlivedRun), None);
            }
            if let Some(root) = member.root {
                let (memory, processes) = runs.entry(root).or_default();
                *memory = memory.saturating_add(member.memory.unwrap_or(0));
                *processes += 1;
            }
        }
        for (root, (memory, processes)) in runs {
            if total_memory.is_some_and(|total| memory > total / 100 * 15) {
                current.insert((root, SignalKind::HeavyRun), Some(memory));
            }
            if processes > self.processors * 4 {
                current.insert((root, SignalKind::CrowdedRun), Some(processes));
            }
        }
        let continuous = self.last_scan.is_some_and(|last| now.saturating_sub(last) <= self.gap_reset_ms);
        self.last_scan = Some(now);
        self.readings = current
            .into_iter()
            .map(|(key, observed)| {
                let since = self.readings.get(&key).filter(|_| continuous).map_or(now, |reading| reading.since);
                (key, Reading { since, last: now, observed })
            })
            .collect();
    }

    /// `moved_bytes` is the running total of memory swapped in and out.
    pub fn observe_swap(&mut self, now: u64, level: PressureLevel, moved_bytes: Option<u64>) {
        let Some(moved_bytes) = moved_bytes.filter(|_| matches!(level, PressureLevel::Warn | PressureLevel::Critical)) else {
            self.swap_window = None;
            self.swap = None;
            return;
        };
        let window = self.swap_window.get_or_insert(SwapWindow { started: now, start_bytes: moved_bytes });
        let elapsed = now.saturating_sub(window.started);
        let Some(moved) = moved_bytes.checked_sub(window.start_bytes).filter(|_| elapsed <= MINUTE_MS + self.gap_reset_ms) else {
            self.swap_window = Some(SwapWindow { started: now, start_bytes: moved_bytes });
            self.swap = None;
            return;
        };
        if elapsed < MINUTE_MS {
            return;
        }
        let started = window.started;
        self.swap_window = Some(SwapWindow { started: now, start_bytes: moved_bytes });
        let rate = u64::try_from(u128::from(moved) * u128::from(MINUTE_MS) / u128::from(elapsed)).unwrap_or(u64::MAX);
        self.swap = (rate >= 512 * 1024 * 1024).then(|| Reading { since: self.swap.as_ref().map_or(started, |reading| reading.since), last: now, observed: Some(rate) });
    }

    pub fn of_process(&self, key: ProcessKey) -> Vec<Signal> {
        [SignalKind::HeavyRun, SignalKind::CrowdedRun, SignalKind::SustainedCpu, SignalKind::OutlivedRun]
            .into_iter()
            .filter_map(|kind| shown(kind, self.readings.get(&(key, kind))?))
            .collect()
    }

    pub fn of_host(&self) -> Vec<Signal> {
        self.swap.iter().filter_map(|reading| shown(SignalKind::SwapChurn, reading)).collect()
    }
}

fn shown(kind: SignalKind, reading: &Reading) -> Option<Signal> {
    let held_ms = reading.last.saturating_sub(reading.since);
    (held_ms >= kind.hold_ms()).then_some(Signal { kind, observed: reading.observed, held_ms })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::awareness::model::{ProcessScan, ProcessSnapshot, SignalKind::*};
    use crate::awareness::platform::PressureReading;
    use crate::awareness::tracker::{RuleSettings, Tracker};

    const GIB: u64 = 1024 * 1024 * 1024;
    const STEP_MS: u64 = 2_000;
    const ROOT: ProcessKey = ProcessKey { pid: 100, start: 10 };

    fn process(pid: u32, ppid: u32, memory: u64, cpu_ms: u64) -> ProcessSnapshot {
        let start = u64::from(pid) / 10;
        ProcessSnapshot { pid, ppid, pgid: pid, uid: 501, start, name: format!("p{pid}"), footprint_bytes: Some(memory), resident_bytes: None, peak_bytes: None, cpu_time_ns: Some(cpu_ms * 1_000_000), disk_read_bytes: None, disk_write_bytes: None }
    }

    /// Replays a trace on a 16 GiB, 2-CPU host and returns what is shown at its end, by PID (0 for the host).
    fn replay(minutes: u64, level: PressureLevel, swapped_per_minute: u64, trace: impl Fn(u64) -> Vec<ProcessSnapshot>) -> Vec<(u32, SignalKind)> {
        let mut tracker = Tracker::new(RuleSettings { processors: 2, ..RuleSettings::default() }, None, None);
        let mut now = 0;
        while now <= minutes * MINUTE_MS {
            now += STEP_MS;
            let swapped = swapped_per_minute * now / MINUTE_MS;
            tracker.observe_pressure(PressureReading { mono_ms: now, wall_ms: now, level, total_bytes: 16 * GIB, available_bytes: None, swap_in_bytes: Some(0), swap_out_bytes: Some(swapped) });
            let processes = trace(now);
            tracker.observe_processes(&ProcessScan { mono_ms: now, wall_ms: now, listed: processes.len() as u32, denied: 0, elapsed_ms: 0, processes, complete: true });
            if now == STEP_MS {
                tracker.register(ROOT, None, now, now).unwrap();
            }
            assert!(tracker.active_warnings(now).is_empty(), "diagnostic became a warning at {now}");
        }
        let mut shown: Vec<(u32, SignalKind)> = tracker.status(now, now).signals.iter().map(|signal| (0, signal.kind)).collect();
        for process in tracker.processes(now) {
            shown.extend(process.signals.iter().map(|signal| (process.key.pid, signal.kind)));
        }
        shown.sort_by_key(|(pid, _)| *pid);
        shown
    }

    fn quiet(minutes: u64, trace: impl Fn(u64) -> Vec<ProcessSnapshot>) -> Vec<(u32, SignalKind)> {
        replay(minutes, PressureLevel::Normal, 0, trace)
    }

    #[test]
    fn completion_needs_an_exited_root_and_a_minute_of_both_readings() {
        use crate::awareness::model::{Owner, RuleKind, Workload, WorkloadState};
        let owner: Owner = deser_json::from_str(r#"{"run_id":"build"}"#).unwrap();
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let scan = |now, live, memory, cpu| {
            let mut processes = vec![process(200, if live { 100 } else { 1 }, memory, cpu)];
            if live { processes.push(root()); }
            ProcessScan { mono_ms: now, wall_ms: now, listed: processes.len() as u32, denied: 0, elapsed_ms: 0, processes, complete: true }
        };
        tracker.observe_processes(&scan(1000, true, GIB, 1000));
        let mut work = Workload { state: WorkloadState::Running, timeout_seconds: Some(5), output_bytes: Some(0) };
        tracker.report_workload(ROOT, Some(owner.clone()), work.clone(), 1000, 1000).unwrap();
        for now in (3000..=65000).step_by(2000) {
            tracker.observe_processes(&scan(now, true, GIB, now));
        }
        assert!(tracker.active_warnings(65000).is_empty());
        work.output_bytes = Some(10);
        tracker.report_workload(ROOT, Some(owner.clone()), work.clone(), 65000, 65000).unwrap();
        let view = tracker.explain(ROOT.pid, 65000).unwrap();
        assert!(view.signals.iter().any(|s| s.kind == DeadlineExceeded && s.observed == Some(0)));
        work.state = WorkloadState::Completed;
        tracker.report_workload(ROOT, Some(owner.clone()), work.clone(), 65000, 65000).unwrap();
        assert!(tracker.report_workload(ROOT, Some(owner), work, 66000, 66000).is_err());
        for now in (67000..=191000).step_by(2000) {
            let memory = if now <= 129000 { GIB - 1 } else { GIB };
            tracker.observe_processes(&scan(now, false, memory, now));
            if now < 191000 { assert!(tracker.active_warnings(now).is_empty()); }
        }
        let warnings = tracker.warnings_for(ROOT, 191000);
        assert_eq!(warnings.len(), 1);
        assert_eq!(warnings[0].rule, RuleKind::ActiveAfterCompletion);
        assert_eq!(warnings[0].subject.as_ref().unwrap().key.pid, 200);
        assert!(tracker.observe_processes(&scan(193000, false, GIB, 193000)).is_empty());
        let mut restarted = Tracker::new(RuleSettings::test(), None, None);
        restarted.restore_checkpoint(tracker.checkpoint());
        restarted.observe_processes(&scan(195000, false, GIB, 195000));
        restarted.observe_processes(&scan(197000, false, GIB, 197000));
        assert_eq!(restarted.warnings_for(ROOT, 197000)[0].id, warnings[0].id);
        restarted.observe_processes(&scan(199000, false, GIB, 197000));
        assert!(restarted.active_warnings(199000).is_empty());
    }

    fn root() -> ProcessSnapshot {
        process(100, 1, GIB / 4, 0)
    }

    #[test]
    fn a_surviving_worker_needs_completion_and_both_resource_thresholds() {
        use crate::awareness::model::{Owner, RuleKind, Workload, WorkloadState};
        use WorkloadState::{Completed, Running, TimedOut};
        for (state, memory, cpu, expected) in [
            (Completed, GIB, 90, true),
            (Completed, GIB - 1, 100, false),
            (Completed, GIB, 89, false),
            (TimedOut, GIB, 100, false),
            (Running, GIB, 100, false),
        ] {
            let mut tracker = Tracker::new(RuleSettings::default(), None, None);
            let owner: Owner = deser_json::from_str(r#"{"run_id":"build"}"#).unwrap();
            for now in (0..=90_000).step_by(STEP_MS as usize) {
                let live = now <= 10_000;
                let mut processes = vec![process(200, if live { 100 } else { 1 }, memory, now * cpu / 100)];
                if live {
                    processes.push(root());
                }
                tracker.observe_processes(&ProcessScan { mono_ms: now, wall_ms: now, listed: processes.len() as u32, denied: 0, elapsed_ms: 0, processes, complete: true });
                if now == 0 || now == 10_000 {
                    let work = Workload { state: if now == 0 { Running } else { state.clone() }, timeout_seconds: Some(10), output_bytes: None };
                    tracker.report_workload(ROOT, Some(owner.clone()), work, now, now).unwrap();
                }
                let warnings = tracker.active_warnings(now);
                if expected && now >= 72_000 {
                    assert_eq!(warnings.len(), 1);
                    assert_eq!(warnings[0].rule, RuleKind::ActiveAfterCompletion);
                } else {
                    assert!(warnings.is_empty(), "{state:?} {memory} {cpu} at {now}");
                }
            }
        }
    }

    #[test]
    fn growth_requires_three_consecutive_minutes_at_the_production_rate() {
        use crate::awareness::model::RuleKind;
        for (rate, minutes, expected) in [(GIB / 2, 3, true), (GIB / 2 - 1, 3, false), (GIB, 2, false)] {
            let mut tracker = Tracker::new(RuleSettings::default(), None, None);
            for now in (0..=3 * MINUTE_MS).step_by(STEP_MS as usize) {
                let bytes = GIB + rate * now.min(minutes * MINUTE_MS) / MINUTE_MS;
                let processes = vec![process(100, 1, bytes, 0)];
                tracker.observe_processes(&ProcessScan { mono_ms: now, wall_ms: now, listed: 1, denied: 0, elapsed_ms: 0, processes, complete: true });
                let warnings = tracker.active_warnings(now);
                if expected && now == 3 * MINUTE_MS {
                    assert_eq!(warnings.len(), 1);
                    assert_eq!(warnings[0].rule, RuleKind::ProcessMemoryGrowth);
                } else {
                    assert!(warnings.is_empty(), "rate={rate} minutes={minutes} now={now}");
                }
            }
        }
    }

    #[test]
    fn overdue_work_exposes_progress_age_without_guessing_why_output_stopped() {
        use crate::awareness::model::{Owner, Workload, WorkloadState};
        for (name, busy, advances, limit, age) in [
            ("blocked", false, false, Some(60), Some(20 * MINUTE_MS)),
            ("silent spin", true, false, Some(60), Some(20 * MINUTE_MS)),
            ("long build", true, true, Some(60), Some(0)),
            ("within budget", true, false, Some(1200), None),
            ("unbounded", false, false, None, None),
        ] {
            let owner: Owner = deser_json::from_str(r#"{"run_id":"build"}"#).unwrap();
            let mut tracker = Tracker::new(RuleSettings::default(), None, None);
            let end = 20 * MINUTE_MS;
            for now in (0..=end).step_by(STEP_MS as usize) {
                let processes = vec![process(100, 1, GIB, if busy { now } else { 0 })];
                tracker.observe_processes(&ProcessScan { mono_ms: now, wall_ms: now, listed: 1, denied: 0, elapsed_ms: 0, processes, complete: true });
                if now % 10_000 == 0 {
                    let work = Workload { state: WorkloadState::Running, timeout_seconds: limit, output_bytes: Some(if advances { now } else { 0 }) };
                    tracker.report_workload(ROOT, Some(owner.clone()), work, now, now).unwrap();
                }
                assert!(tracker.active_warnings(now).is_empty(), "{name} at {now}");
            }
            let signals = tracker.explain(ROOT.pid, end).unwrap().signals;
            assert_eq!(signals.iter().any(|s| s.kind == SustainedCpu), busy, "{name}");
            assert_eq!(signals.iter().find(|s| s.kind == DeadlineExceeded).map(|s| s.observed), age.map(Some), "{name}");
        }
    }

    #[test]
    fn a_run_is_heavy_by_the_sum_of_its_processes_once_it_lasts() {
        let workers = |now: u64, count: u32, bytes: u64, from: u64| {
            let mut processes = vec![root(), process(900, 1, 8 * GIB, 0)];
            processes.extend((0..count).filter(|_| now >= from).map(|index| process(110 + index * 10, 100, bytes, 0)));
            processes
        };
        assert_eq!(quiet(3, |now| workers(now, 4, GIB, 0)), [(100, HeavyRun)]);
        assert_eq!(quiet(3, |now| workers(now, 4, GIB / 2, 0)), []);
        assert_eq!(quiet(3, |now| workers(now, 4, GIB, 150_000)), [], "a link step that has just started");
    }

    #[test]
    fn many_live_processes_are_shown_but_a_churning_build_is_not() {
        let pool = |count: u32| (0..count).map(|index| process(110 + index * 10, 100, 1, 0)).chain([root()]).collect::<Vec<_>>();
        assert_eq!(quiet(3, |_| pool(8)), [(100, CrowdedRun)]);
        assert_eq!(quiet(3, |_| pool(6)), []);
        let compilers = |now: u64| (0..6).map(|index| process(1_000 + (now / STEP_MS * 6 + index) as u32 * 10, 100, 1, 0)).chain([root()]).collect::<Vec<_>>();
        assert_eq!(quiet(3, compilers), [], "six short compilers at a time");
    }

    #[test]
    fn a_busy_process_is_shown_after_five_minutes_whether_it_spins_or_works() {
        let worker = |cpu_ms: u64| vec![root(), process(110, 100, 1, cpu_ms)];
        assert_eq!(quiet(6, |now| worker(now)), [(110, SustainedCpu)]);
        assert_eq!(quiet(4, |now| worker(now)), [], "a four-minute compile");
        assert_eq!(quiet(6, |now| worker(now / 2)), [], "half of a CPU");
        assert_eq!(quiet(6, |now| worker(now - now / 240_000 * STEP_MS)), [], "a pause restarts the interval");
    }

    #[test]
    fn a_worker_left_by_its_run_is_shown_after_a_minute() {
        let left_at = |exit: u64| move |now: u64| if now < exit { vec![root(), process(110, 100, 1, 0)] } else { vec![process(110, 1, 1, 0)] };
        assert_eq!(quiet(5, left_at(60_000)), [(110, OutlivedRun)]);
        assert_eq!(quiet(5, left_at(270_000)), [], "still inside the grace period");
        assert_eq!(quiet(5, left_at(u64::MAX)), [], "a waiting supervisor");
        assert_eq!(quiet(5, |_| vec![root(), process(900, 1, 1, 0)]), [], "a service that no run started");
    }

    #[test]
    fn swapping_is_shown_only_with_memory_pressure() {
        let idle = |_| vec![root()];
        assert_eq!(replay(3, PressureLevel::Warn, GIB, idle), [(0, SwapChurn)]);
        assert_eq!(replay(3, PressureLevel::Warn, GIB / 4, idle), []);
        assert_eq!(replay(3, PressureLevel::Normal, GIB, idle), []);
        assert_eq!(replay(3, PressureLevel::Unknown, GIB, idle), []);
    }

    #[test]
    fn the_shown_interval_ends_at_the_last_sample() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        for now in (0..=120_000).step_by(2_000) {
            tracker.observe_processes(&ProcessScan { mono_ms: now, wall_ms: now, listed: 1, denied: 0, elapsed_ms: 0, processes: vec![process(110, 1, 1, now)], complete: true });
        }
        assert!(tracker.explain(110, 900_000).unwrap().signals.is_empty());
    }

    #[test]
    fn swapping_ends_with_the_pressure() {
        let mut signals = Signals::new(2, 15_000);
        let swap = |signals: &mut Signals, from: u64, to: u64, level| {
            for now in (from..=to).step_by(2_000) {
                signals.observe_swap(now, level, Some(now * 20_000_000));
            }
            signals.of_host().first().map(|signal| signal.held_ms)
        };
        assert_eq!(swap(&mut signals, 0, 58_000, PressureLevel::Normal), None);
        assert_eq!(swap(&mut signals, 60_000, 62_000, PressureLevel::Critical), None);
        assert_eq!(swap(&mut signals, 64_000, 130_000, PressureLevel::Critical), Some(60_000));
        assert_eq!(swap(&mut signals, 132_000, 132_000, PressureLevel::Normal), None);
    }

    #[test]
    fn an_extra_scan_does_not_hide_a_busy_process() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        for now in (0..=360_000).step_by(2_000).flat_map(|now| [now, now + 25]) {
            let coarse = now / 10 * 10;
            tracker.observe_processes(&ProcessScan { mono_ms: now, wall_ms: now, listed: 1, denied: 0, elapsed_ms: 0, processes: vec![process(110, 1, 1, coarse)], complete: true });
        }
        assert_eq!(tracker.explain(110, 360_025).unwrap().signals.len(), 1);
    }

    #[test]
    fn a_gap_in_the_scans_restarts_every_interval() {
        let mut signals = Signals::new(2, 15_000);
        let member = || [Member { key: ROOT, cpu_percent: Some(100), memory: None, root: None, root_exited: false }];
        for now in (0..=300_000).step_by(2_000) {
            signals.observe_processes(now, None, &member());
        }
        assert_eq!(signals.of_process(ROOT).len(), 1);
        signals.observe_processes(320_000, None, &member());
        assert!(signals.of_process(ROOT).is_empty());
    }
}
