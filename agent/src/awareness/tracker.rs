use super::model::*;
use super::platform::PressureReading;
use super::signals::{Member, Signals};
use std::collections::{HashMap, HashSet, VecDeque};

#[derive(Debug, Clone)]
pub struct RuleSettings {
    pub growth_threshold_bytes_per_min: u64,
    pub growth_consecutive_windows: u32,
    pub growth_window_ms: u64,
    pub growth_recovery_windows: u32,
    pub pressure_recovery_ms: u64,
    pub stale_after_ms: u64,
    pub gap_reset_ms: u64,
    pub process_retention_ms: u64,
    pub journal_capacity: usize,
    pub processors: u64,
}

impl Default for RuleSettings {
    fn default() -> Self {
        Self {
            growth_threshold_bytes_per_min: 512 * 1024 * 1024,
            growth_consecutive_windows: 3,
            growth_window_ms: 60_000,
            growth_recovery_windows: 2,
            pressure_recovery_ms: 30_000,
            stale_after_ms: 10_000,
            gap_reset_ms: 15_000,
            process_retention_ms: 120_000,
            journal_capacity: 256,
            processors: std::thread::available_parallelism().map_or(1, |count| count.get() as u64),
        }
    }
}

#[cfg(test)]
impl RuleSettings {
    pub(crate) fn test() -> Self {
        Self {
            growth_threshold_bytes_per_min: 1_000,
            growth_consecutive_windows: 3,
            growth_window_ms: 1_000,
            growth_recovery_windows: 2,
            pressure_recovery_ms: 3_000,
            stale_after_ms: 2_000,
            gap_reset_ms: 4_000,
            process_retention_ms: 10_000,
            journal_capacity: 64,
            processors: 2,
        }
    }
}

pub const MAX_REGISTRATIONS: usize = 256;
/// Linux counts CPU time in 10 ms steps, and a registration can scan right after another scan.
const MIN_CPU_INTERVAL_MS: u64 = 500;
/// Exceeds any number of events a journal can lose between checkpoints.
const SEQUENCE_RESTART_MARGIN: u64 = 1_000_000;
/// Far more than a collector can publish, so starts at different times never share a sequence.
const SEQUENCES_PER_MS: u64 = 1_000;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum WarningKey {
    HostPressure,
    Growth(ProcessKey),
    AfterCompletion(ProcessKey),
}

#[derive(Debug, Clone)]
struct ProcessTrack {
    snapshot: ProcessSnapshot,
    last_seen_mono: u64,
    missing_since: Option<u64>,
    cpu_percent: Option<u32>,
    /// The sample that the next CPU percentage is measured from.
    cpu_base: Option<(u64, u64)>,
    memory_source: Option<MemorySource>,
    window_start_mono: u64,
    window_start_memory: Option<u64>,
    consecutive_growth_windows: u32,
    low_growth_windows: u32,
    last_growth_rate: Option<u64>,
    active_after: Option<(ProcessKey, u64)>,
}

impl WarningKey {
    fn process(&self) -> Option<ProcessKey> {
        match self {
            Self::HostPressure => None,
            Self::Growth(key) | Self::AfterCompletion(key) => Some(*key),
        }
    }
}

impl ProcessTrack {
    /// The next readable sample becomes the baseline.
    fn reset_growth(&mut self, now_ms: u64) {
        self.window_start_mono = now_ms;
        self.window_start_memory = None;
        self.consecutive_growth_windows = 0;
        self.low_growth_windows = 0;
        self.last_growth_rate = None;
    }
}

pub struct Tracker {
    settings: RuleSettings,
    boot_id: Option<String>,
    host_id: Option<String>,
    next_sequence: u64,
    episode_counter: u64,
    /// The cursor that ended the restored journal, and the one it continues from.
    resumed: Option<(u64, u64)>,
    journal: VecDeque<JournalEntry>,
    active: HashMap<WarningKey, WarningView>,
    processes: HashMap<ProcessKey, ProcessTrack>,
    links: HashMap<ProcessKey, ProcessKey>,
    registrations: HashMap<ProcessKey, Registration>,
    pressure: Option<PressureView>,
    last_pressure_read_mono: Option<u64>,
    last_good_pressure_mono: Option<u64>,
    pressure_ok_since: Option<u64>,
    last_wall_ms: u64,
    last_process_scan_mono: Option<u64>,
    scanning_since: Option<u64>,
    revision: u64,
    links_revision: u64,
    signals: Signals,
    coverage: CoverageView,
}

impl Tracker {
    pub fn new(settings: RuleSettings, boot_id: Option<String>, host_id: Option<String>) -> Self {
        Self {
            signals: Signals::new(settings.processors, settings.gap_reset_ms),
            settings,
            boot_id,
            host_id,
            next_sequence: 1,
            episode_counter: 0,
            resumed: None,
            journal: VecDeque::new(),
            active: HashMap::new(),
            processes: HashMap::new(),
            links: HashMap::new(),
            registrations: HashMap::new(),
            pressure: None,
            last_pressure_read_mono: None,
            last_good_pressure_mono: None,
            pressure_ok_since: None,
            last_wall_ms: 0,
            last_process_scan_mono: None,
            scanning_since: None,
            revision: 0,
            links_revision: 0,
            coverage: CoverageView::default(),
        }
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    pub fn links_revision(&self) -> u64 {
        self.links_revision
    }

    /// Continues in an unused sequence range, so the cursor of an event that was never
    /// checkpointed reads as a gap instead of matching a later event.
    pub fn begin_journal_at(&mut self, wall_ms: u64) {
        let before = self.cursor();
        self.next_sequence = wall_ms.saturating_mul(SEQUENCES_PER_MS).max(self.next_sequence.saturating_add(SEQUENCE_RESTART_MARGIN));
        self.resumed = Some((before, self.cursor()));
    }

    pub fn cursor(&self) -> u64 {
        self.next_sequence.saturating_sub(1)
    }

    pub fn checkpoint(&self) -> Checkpoint {
        let mut ancestry = HashMap::new();
        for key in self.processes.keys().copied().chain(self.active.keys().filter_map(WarningKey::process)) {
            let Some(root) = self.owning_registration(key).map(|registration| registration.root) else { continue };
            let mut current = key;
            while current != root {
                let Some(parent) = self.links.get(&current).copied() else { break };
                if ancestry.insert(current, parent).is_some() {
                    break;
                }
                current = parent;
            }
        }
        Checkpoint {
            version: PROTOCOL_VERSION,
            boot_id: self.boot_id.clone(),
            next_sequence: self.next_sequence,
            episode_counter: self.episode_counter,
            active: self.active.values().cloned().collect(),
            journal: self.journal.iter().cloned().collect(),
            registrations: self.registrations.values().cloned().collect(),
            links: ancestry.into_iter().map(|(child, parent)| AncestryLink { child, parent }).collect(),
        }
    }

    pub fn restore_checkpoint(&mut self, checkpoint: Checkpoint) {
        if checkpoint.version != PROTOCOL_VERSION || checkpoint.boot_id != self.boot_id {
            return;
        }
        let mut max_sequence = 0u64;
        let mut active = HashMap::new();
        for warning in checkpoint.active.into_iter().take(self.settings.journal_capacity.max(1) * 4) {
            if warning.id.is_empty() || warning.id.len() > 256 || warning.status != WarningStatus::Active {
                continue;
            }
            let key = match warning.rule {
                RuleKind::HostPressureCritical => {
                    if warning.subject.is_some() {
                        continue;
                    }
                    WarningKey::HostPressure
                }
                RuleKind::ProcessMemoryGrowth | RuleKind::ActiveAfterCompletion => {
                    let Some(subject) = warning.subject.as_ref() else { continue };
                    if subject.key.pid == 0 {
                        continue;
                    }
                    if warning.rule == RuleKind::ActiveAfterCompletion {
                        WarningKey::AfterCompletion(subject.key)
                    } else {
                        WarningKey::Growth(subject.key)
                    }
                }
            };
            max_sequence = max_sequence.max(warning.sequence);
            if key == WarningKey::HostPressure {
                self.last_good_pressure_mono = Some(warning.updated_mono_ms);
            }
            active.insert(key, warning);
        }
        let mut journal: Vec<JournalEntry> = checkpoint
            .journal
            .into_iter()
            .filter(|JournalEntry { warning: event, .. }| event.id.len() <= 256)
            .collect();
        journal.sort_by_key(|entry| entry.warning.sequence);
        max_sequence = max_sequence.max(journal.last().map_or(0, |entry| entry.warning.sequence));
        let capacity = self.settings.journal_capacity.max(1);
        if journal.len() > capacity {
            let excess = journal.len() - capacity;
            journal.drain(..excess);
        }
        self.active = active;
        self.journal = journal.into_iter().collect();
        self.next_sequence = checkpoint.next_sequence.max(max_sequence.saturating_add(1)).max(1);
        self.episode_counter = checkpoint.episode_counter;
        for mut registration in checkpoint.registrations.into_iter().take(MAX_REGISTRATIONS) {
            if registration.root.pid == 0 {
                continue;
            }
            registration.owner = registration.owner.map(Owner::sanitize);
            if registration.owner.as_ref().is_some_and(Owner::is_empty) {
                registration.owner = None;
            }
            self.registrations.insert(registration.root, registration);
        }
        for link in checkpoint.links {
            if link.child != link.parent && link.parent.start <= link.child.start {
                self.links.insert(link.child, link.parent);
            }
        }
        self.revision = self.revision.saturating_add(1);
    }

    fn next_sequence(&mut self) -> u64 {
        let value = self.next_sequence;
        self.next_sequence = self.next_sequence.saturating_add(1);
        value
    }

    fn push_event(&mut self, mut warning: WarningView) -> WarningView {
        self.revision = self.revision.saturating_add(1);
        warning.sequence = self.next_sequence();
        if self.journal.len() >= self.settings.journal_capacity.max(1) {
            self.journal.pop_front();
            self.coverage.journal_dropped = self.coverage.journal_dropped.saturating_add(1);
        }
        let recipients = match &warning.subject {
            Some(subject) => self.lineage(subject.key).filter(|key| self.registrations.contains_key(key) || self.processes.contains_key(key)).collect(),
            None => Vec::new(),
        };
        self.journal.push_back(JournalEntry { warning: warning.clone(), recipients });
        warning
    }

    fn mark_lost(&mut self, key: WarningKey, age_ms: u64) -> Option<WarningView> {
        let mut warning = self.active.get(&key).filter(|warning| warning.transition != Transition::Lost)?.clone();
        warning.transition = Transition::Lost;
        warning.stale = true;
        warning.stale_for_ms = age_ms;
        warning.evidence.sample_age_ms = age_ms;
        warning.evidence.trend = Trend::Unobserved;
        let event = self.push_event(warning);
        self.active.insert(key, event.clone());
        Some(event)
    }

    fn episode_id(&mut self, rule: RuleKind, suffix: &str, wall_ms: u64) -> String {
        self.episode_counter = self.episode_counter.saturating_add(1);
        format!("{}-{:x}-{}-{}", rule.as_str(), wall_ms, self.episode_counter, suffix)
    }

    pub fn observe_pressure(&mut self, reading: PressureReading) -> Vec<WarningView> {
        let mut emitted = Vec::new();
        self.coverage.pressure_reads = self.coverage.pressure_reads.saturating_add(1);
        let now = reading.mono_ms;
        self.last_wall_ms = reading.wall_ms;
        if let Some(previous) = self.last_pressure_read_mono {
            if now < previous || now.saturating_sub(previous) > self.settings.gap_reset_ms {
                self.pressure_ok_since = None;
            }
        }
        self.last_pressure_read_mono = Some(now);
        let level = reading.level;
        self.signals.observe_swap(now, level, reading.swap_in_bytes.zip(reading.swap_out_bytes).map(|(swapped_in, swapped_out)| swapped_in.saturating_add(swapped_out)));
        self.pressure = Some(PressureView {
            level,
            total_bytes: reading.total_bytes,
            available_bytes: reading.available_bytes,
            swap_in_bytes: reading.swap_in_bytes,
            swap_out_bytes: reading.swap_out_bytes,
            observed_mono_ms: now,
            observed_wall_ms: reading.wall_ms,
            age_ms: 0,
            stale: false,
        });
        if level != PressureLevel::Unknown {
            self.last_good_pressure_mono = Some(now);
        }
        let key = WarningKey::HostPressure;
        match level {
            PressureLevel::Critical => {
                self.pressure_ok_since = None;
                if let Some(mut existing) = self.active.get(&key).cloned() {
                    existing.updated_mono_ms = now;
                    existing.updated_wall_ms = reading.wall_ms;
                    existing.stale = false;
                    existing.stale_for_ms = 0;
                    existing.evidence.observed = Some(4);
                    existing.evidence.sample_age_ms = 0;
                    existing.confidence = Confidence::Host;
                    existing.evidence.trend = Trend::Critical;
                    if existing.transition == Transition::Lost {
                        existing.transition = Transition::Escalation;
                        existing = self.push_event(existing);
                        emitted.push(existing.clone());
                    }
                    self.active.insert(key, existing);
                } else {
                    let id = self.episode_id(RuleKind::HostPressureCritical, "host", reading.wall_ms);
                    let warning = WarningView {
                        id,
                        rule: RuleKind::HostPressureCritical,
                        severity: Severity::Critical,
                        status: WarningStatus::Active,
                        transition: Transition::Opening,
                        sequence: 0,
                        opened_mono_ms: now,
                        opened_wall_ms: reading.wall_ms,
                        updated_mono_ms: now,
                        updated_wall_ms: reading.wall_ms,
                        duration_ms: 0,
                        confidence: Confidence::Host,
                        stale: false,
                        stale_for_ms: 0,
                        subject: None,
                        owner: None,
                        evidence: Evidence {
                            metric: Metric::MemoryPressure,
                            observed: Some(4),
                            baseline: None,
                            rate_bytes_per_min: None,
                            threshold: 4,
                            unit: Unit::KernelLevel,
                            sample_age_ms: 0,
                            trend: Trend::Critical,
                        },
                    };
                    let event = self.push_event(warning);
                    self.active.insert(key, event.clone());
                    emitted.push(event);
                }
            }
            PressureLevel::Unknown => {
                self.pressure_ok_since = None;
                self.check_pressure_staleness(now, &mut emitted);
            }
            PressureLevel::Normal | PressureLevel::Warn => {
                if self.active.contains_key(&key) {
                    let ok_since = *self.pressure_ok_since.get_or_insert(now);
                    if now.saturating_sub(ok_since) >= self.settings.pressure_recovery_ms {
                        if let Some(mut existing) = self.active.remove(&key) {
                            existing.status = WarningStatus::Recovered;
                            existing.transition = Transition::Recovery;
                            existing.updated_mono_ms = now;
                            existing.updated_wall_ms = reading.wall_ms;
                            existing.duration_ms = now.saturating_sub(existing.opened_mono_ms);
                            existing.stale = false;
                            existing.stale_for_ms = 0;
                            existing.evidence.observed = Some(if level == PressureLevel::Normal { 1 } else { 2 });
                            existing.evidence.sample_age_ms = 0;
                            existing.evidence.trend = Trend::Recovered;
                            emitted.push(self.push_event(existing));
                        }
                        self.pressure_ok_since = None;
                    }
                } else {
                    self.pressure_ok_since = None;
                }
            }
        }
        emitted
    }

    pub fn note_pressure_failure(&mut self, mono_ms: u64) -> Vec<WarningView> {
        self.coverage.pressure_failures = self.coverage.pressure_failures.saturating_add(1);
        self.pressure_ok_since = None;
        let mut emitted = Vec::new();
        self.check_pressure_staleness(mono_ms, &mut emitted);
        emitted
    }

    fn check_pressure_staleness(&mut self, now: u64, emitted: &mut Vec<WarningView>) {
        let Some(good) = self.last_good_pressure_mono else { return };
        let age = now.saturating_sub(good);
        if age >= self.settings.stale_after_ms {
            emitted.extend(self.mark_lost(WarningKey::HostPressure, age));
        }
    }

    /// The caller must have verified `root` against the kernel; a retained but exited process is refused.
    pub fn register(&mut self, root: ProcessKey, owner: Option<Owner>, mono_ms: u64, wall_ms: u64) -> Result<Registration, &'static str> {
        let Some(track) = self.processes.get(&root).filter(|track| track.missing_since.is_none()) else {
            return Err("pid is not currently observed");
        };
        let uid = Some(track.snapshot.uid);
        let owner = owner.map(Owner::sanitize);
        if owner.as_ref().is_some_and(Owner::is_empty) {
            return Err("owner labels are empty");
        }
        if self.registrations.len() >= MAX_REGISTRATIONS && !self.registrations.contains_key(&root) {
            return Err("registration capacity is exhausted");
        }
        let registration = Registration { root, uid, owner, registered_mono_ms: mono_ms, registered_wall_ms: wall_ms, workload: None, progress_mono_ms: None };
        self.registrations.insert(root, registration.clone());
        self.revision = self.revision.saturating_add(1);
        Ok(registration)
    }

    pub fn report_workload(&mut self, root: ProcessKey, owner: Option<Owner>, report: Workload, now: u64, wall: u64) -> Result<Registration, &'static str> {
        let owner = owner.map(Owner::sanitize);
        if owner.as_ref().and_then(|o| o.run_id.as_ref()).is_none() || report.timeout_seconds == Some(0) {
            return Err("workload needs a run id and a positive timeout if supplied");
        }
        if self.registrations.get(&root).is_none_or(|r| r.workload.is_none()) {
            if report.state != WorkloadState::Running {
                return Err("missing running workload");
            }
            self.register(root, owner.clone(), now, wall)?;
        }
        let reg = self.registrations.get_mut(&root).ok_or("missing registration")?;
        if reg.owner != owner {
            return Err("workload owner changed");
        }
        if let Some(previous) = &reg.workload {
            if previous.state != WorkloadState::Running || report.timeout_seconds != previous.timeout_seconds || report.output_bytes < previous.output_bytes {
                return Err("invalid workload transition");
            }
        }
        if report.output_bytes != reg.workload.as_ref().and_then(|w| w.output_bytes) {
            reg.progress_mono_ms = Some(now);
        }
        reg.workload = Some(report);
        self.revision = self.revision.saturating_add(1);
        Ok(reg.clone())
    }

    pub fn unregister(&mut self, pid: u32, start: Option<u64>) -> bool {
        let matches: Vec<ProcessKey> = self
            .registrations
            .keys()
            .copied()
            .filter(|key| key.pid == pid && start.is_none_or(|start| start == key.start))
            .collect();
        if !matches.is_empty() {
            self.revision = self.revision.saturating_add(1);
        }
        for key in &matches {
            self.registrations.remove(key);
        }
        !matches.is_empty()
    }

    pub fn observe_processes(&mut self, scan: &ProcessScan) -> Vec<WarningView> {
        let mut emitted = Vec::new();
        if self.last_process_scan_mono.is_some_and(|previous| scan.mono_ms < previous) {
            return emitted;
        }
        self.coverage.process_scans = self.coverage.process_scans.saturating_add(1);
        self.coverage.processes_listed = scan.listed;
        self.coverage.processes_observed = scan.processes.len() as u32;
        self.coverage.processes_denied = scan.denied;
        self.coverage.process_scan_ms = scan.elapsed_ms;
        let now = scan.mono_ms;
        self.last_wall_ms = scan.wall_ms;
        // An unscanned interval is not evidence of absence, so it counts only up to the gap limit.
        let unscanned = self.last_process_scan_mono.map_or(0, |previous| now.saturating_sub(previous).saturating_sub(self.settings.gap_reset_ms));
        let scanning_since = self.scanning_since.get_or_insert(now);
        *scanning_since = scanning_since.saturating_add(unscanned);
        for since in self.processes.values_mut().filter_map(|track| track.missing_since.as_mut()) {
            *since = since.saturating_add(unscanned);
        }
        self.last_process_scan_mono = Some(now);

        let seen: HashSet<ProcessKey> = scan.processes.iter().map(ProcessSnapshot::key).collect();
        let mut prior_by_pid: HashMap<u32, ProcessKey> = HashMap::with_capacity(self.processes.len());
        for key in self.processes.keys() {
            let latest = prior_by_pid.entry(key.pid).or_insert(*key);
            if key.start > latest.start {
                *latest = *key;
            }
        }
        let by_pid: HashMap<u32, ProcessSnapshot> = scan.processes.iter().map(|snapshot| (snapshot.pid, snapshot.clone())).collect();

        let keys_to_mark: Vec<ProcessKey> = self.processes.keys().copied().filter(|key| !seen.contains(key)).collect();
        for key in keys_to_mark {
            if let Some(track) = self.processes.get_mut(&key) {
                if track.missing_since.is_none() {
                    track.missing_since = Some(now);
                }
            }
        }

        for snapshot in &scan.processes {
            let key = snapshot.key();
            let previous = self.processes.get(&key).cloned();
            let mut track = match previous {
                Some(track) => track,
                None => ProcessTrack {
                    snapshot: snapshot.clone(),
                    last_seen_mono: now,
                    missing_since: None,
                    cpu_percent: None,
                    cpu_base: None,
                    memory_source: snapshot.memory().map(|(_, source)| source),
                    window_start_mono: now,
                    window_start_memory: None,
                    consecutive_growth_windows: 0,
                    low_growth_windows: 0,
                    last_growth_rate: None,
                    active_after: None,
                },
            };
            if track.missing_since.is_some() {
                track.active_after = None;
            }
            if track.last_seen_mono > 0 && now.saturating_sub(track.last_seen_mono) > self.settings.gap_reset_ms {
                track.reset_growth(now);
                track.active_after = None;
                track.cpu_percent = None;
                track.cpu_base = None;
            }
            match (track.cpu_base, snapshot.cpu_time_ns) {
                (Some((since, previous)), Some(current)) if current >= previous => {
                    let elapsed_ms = now.saturating_sub(since);
                    if elapsed_ms >= MIN_CPU_INTERVAL_MS {
                        let percent = u128::from(current - previous) * 100 / (u128::from(elapsed_ms) * 1_000_000);
                        track.cpu_percent = Some(percent.min(u128::from(u32::MAX)) as u32);
                        track.cpu_base = Some((now, current));
                    }
                }
                (_, current) => {
                    track.cpu_percent = None;
                    track.cpu_base = current.map(|current| (now, current));
                }
            }
            if let Some((_, source)) = snapshot.memory() {
                if track.memory_source != Some(source) {
                    track.memory_source = Some(source);
                    track.reset_growth(now);
                }
            }
            track.snapshot = snapshot.clone();
            track.last_seen_mono = now;
            track.missing_since = None;

            let parent_key = self.links.get(&key).copied().filter(|parent| *parent != key).or_else(|| {
                if snapshot.ppid == 0 || snapshot.ppid == snapshot.pid {
                    return None;
                }
                if let Some(parent) = by_pid.get(&snapshot.ppid) {
                    let parent_key = parent.key();
                    return (parent_key != key && parent.start <= snapshot.start).then_some(parent_key);
                }
                prior_by_pid.get(&snapshot.ppid).copied().filter(|old_parent| {
                    *old_parent != key
                        && old_parent.start <= snapshot.start
                        && self.processes.get(old_parent).is_some_and(|parent_track| now.saturating_sub(parent_track.last_seen_mono) <= self.settings.process_retention_ms)
                })
            });
            if let Some(parent_key) = parent_key {
                if self.links.insert(key, parent_key).is_none() && self.owning_registration(parent_key).is_some() {
                    self.links_revision = self.links_revision.saturating_add(1);
                }
            }
            self.processes.insert(key, track);
        }

        self.evaluate_growth(&seen, now, &mut emitted);
        self.end_departed_growth(now, &mut emitted);
        self.prune_processes(now);
        let members = self.members();
        self.evaluate_completed(&members, now, &mut emitted);
        self.check_missing_process_warnings(now, &mut emitted);
        self.coverage.processes_attributed = members.iter().filter(|member| member.root.is_some()).count() as u32;
        self.signals.observe_processes(now, self.pressure.as_ref().map(|pressure| pressure.total_bytes), &members);
        emitted
    }

    fn evaluate_completed(&mut self, members: &[Member], now: u64, emitted: &mut Vec<WarningView>) {
        const MIN_BYTES: u64 = 1 << 30;
        let mut ended: HashSet<_> = self.active.keys().copied()
            .filter(|key| matches!(key, WarningKey::AfterCompletion(_))).collect();
        for member in members {
            let Some(track) = self.processes.get_mut(&member.key) else { continue };
            let Some(root) = member.root.filter(|root| *root != member.key) else {
                track.active_after = None;
                continue;
            };
            let completed = self.registrations.get(&root).and_then(|r| r.workload.as_ref())
                .is_some_and(|w| w.state == WorkloadState::Completed);
            let key = WarningKey::AfterCompletion(member.key);
            if !completed || !member.root_exited || member.memory < Some(MIN_BYTES) {
                track.active_after = None;
                continue;
            }
            // A cumulative CPU counter needs two samples after a collector restart.
            if member.cpu_percent.is_none() && self.active.get(&key).is_some_and(|warning|
                now.saturating_sub(warning.updated_mono_ms) <= self.settings.process_retention_ms) {
                ended.remove(&key);
                continue;
            }
            if member.cpu_percent < Some(90) {
                track.active_after = None;
                continue;
            }
            let since = track.active_after.filter(|(prior, _)| *prior == root).map_or(now, |(_, since)| since);
            track.active_after = Some((root, since));
            ended.remove(&key);
            if let Some(active) = self.active.get_mut(&key) {
                active.updated_mono_ms = now;
                active.updated_wall_ms = self.last_wall_ms;
                active.duration_ms = now.saturating_sub(active.opened_mono_ms);
                active.evidence.observed = member.memory;
                if active.transition == Transition::Lost {
                    active.stale = false;
                    active.stale_for_ms = 0;
                    active.evidence.sample_age_ms = 0;
                    active.evidence.trend = Trend::Stable;
                    active.transition = Transition::Escalation;
                    let fresh = active.clone();
                    let event = self.push_event(fresh);
                    self.active.insert(key, event.clone());
                    emitted.push(event);
                }
            } else if now.saturating_sub(since) >= 60_000 {
                self.open_process(member.key, now, RuleKind::ActiveAfterCompletion, key, Evidence {
                    metric: Metric::ProcessMemory, observed: member.memory, baseline: None, rate_bytes_per_min: None,
                    threshold: MIN_BYTES, unit: Unit::Bytes, sample_age_ms: 0, trend: Trend::Stable,
                }, emitted);
            }
        }
        for key in ended {
            if let Some(mut warning) = self.active.remove(&key) {
                warning.status = WarningStatus::Ended;
                warning.transition = Transition::Ended;
                warning.duration_ms = now.saturating_sub(warning.opened_mono_ms);
                warning.evidence.sample_age_ms = now.saturating_sub(warning.updated_mono_ms);
                emitted.push(self.push_event(warning));
            }
        }
    }

    fn members(&self) -> Vec<Member> {
        self.processes
            .iter()
            .filter(|(_, track)| track.missing_since.is_none())
            .map(|(key, track)| {
                let root = self.owning_registration(*key).map(|registration| registration.root);
                Member {
                    key: *key,
                    cpu_percent: track.cpu_percent,
                    memory: track.snapshot.memory().map(|(bytes, _)| bytes),
                    root,
                    root_exited: root.is_some_and(|root| self.processes.get(&root).is_none_or(|track| track.missing_since.is_some())),
                }
            })
            .collect()
    }

    pub fn note_process_failure(&mut self, mono_ms: u64) -> Vec<WarningView> {
        self.coverage.process_failures = self.coverage.process_failures.saturating_add(1);
        let mut emitted = Vec::new();
        self.check_missing_process_warnings(mono_ms, &mut emitted);
        emitted
    }

    fn attribute(&self, key: ProcessKey) -> (Attribution, Option<u32>, Option<Owner>) {
        match self.owning_registration(key) {
            Some(registration) => {
                let attribution = if registration.root == key { Attribution::RegisteredRoot } else { Attribution::VerifiedDescendant };
                (attribution, registration.uid, registration.owner.clone())
            }
            None => (Attribution::Unknown, None, None),
        }
    }

    /// The process, then its recorded ancestors, nearest first.
    fn lineage(&self, key: ProcessKey) -> impl Iterator<Item = ProcessKey> + '_ {
        std::iter::successors(Some(key), |current| self.links.get(current).copied()).take(self.links.len() + 1)
    }

    fn evaluate_growth(&mut self, seen: &HashSet<ProcessKey>, now: u64, emitted: &mut Vec<WarningView>) {
        let keys: Vec<ProcessKey> = self.processes.keys().copied().filter(|key| seen.contains(key)).collect();
        for key in keys {
            let Some((memory, _source)) = self.processes.get(&key).and_then(|track| track.snapshot.memory()) else {
                if let Some(track) = self.processes.get_mut(&key) {
                    track.reset_growth(now);
                }
                continue;
            };
            let (window_start_mono, window_start_memory, active) = {
                let track = &self.processes[&key];
                let active = self.active.contains_key(&WarningKey::Growth(key));
                (track.window_start_mono, track.window_start_memory, active)
            };
            let Some(start_memory) = window_start_memory else {
                if let Some(track) = self.processes.get_mut(&key) {
                    track.window_start_mono = now;
                    track.window_start_memory = Some(memory);
                }
                if let Some(warning) = self.active.get_mut(&WarningKey::Growth(key)) {
                    warning.updated_mono_ms = now;
                }
                continue;
            };
            let elapsed = now.saturating_sub(window_start_mono);
            if elapsed == 0 {
                continue;
            }
            let growth = memory.saturating_sub(start_memory);
            let rate = u64::try_from(growth as u128 * 60_000 / elapsed as u128).unwrap_or(u64::MAX);
            if elapsed < self.settings.growth_window_ms {
                if let Some(track) = self.processes.get_mut(&key) {
                    track.last_growth_rate = Some(rate);
                }
                if active {
                    self.update_growth_warning(key, now, memory, start_memory, rate, emitted);
                }
                continue;
            }
            let threshold = self.settings.growth_threshold_bytes_per_min;
            let closed = {
                let track = self.processes.get_mut(&key).expect("track exists");
                let windows = elapsed / self.settings.growth_window_ms;
                if rate >= threshold {
                    track.consecutive_growth_windows = track.consecutive_growth_windows.saturating_add(windows.min(u32::MAX as u64) as u32);
                    track.low_growth_windows = 0;
                } else if rate < threshold / 2 {
                    track.consecutive_growth_windows = 0;
                    track.low_growth_windows = track.low_growth_windows.saturating_add(windows.min(u32::MAX as u64) as u32);
                } else {
                    track.consecutive_growth_windows = 0;
                    track.low_growth_windows = 0;
                }
                track.window_start_mono = now;
                track.window_start_memory = Some(memory);
                track.last_growth_rate = Some(rate);
                (track.consecutive_growth_windows, track.low_growth_windows)
            };
            let (consecutive, low) = closed;
            if active {
                self.update_growth_warning(key, now, memory, start_memory, rate, emitted);
                if low >= self.settings.growth_recovery_windows {
                    self.recover_growth(key, now, memory, start_memory, rate, emitted);
                }
            } else if consecutive >= self.settings.growth_consecutive_windows {
                self.open_growth(key, now, memory, start_memory, rate, emitted);
            }
        }
    }

    fn update_growth_warning(&mut self, key: ProcessKey, now: u64, memory: u64, baseline: u64, rate: u64, emitted: &mut Vec<WarningView>) {
        let wall = self.last_wall_ms;
        let warning_key = WarningKey::Growth(key);
        if let Some(mut existing) = self.active.get(&warning_key).cloned() {
            let resumed = existing.transition == Transition::Lost;
            existing.updated_mono_ms = now;
            existing.updated_wall_ms = wall;
            existing.duration_ms = now.saturating_sub(existing.opened_mono_ms);
            existing.stale = false;
            existing.stale_for_ms = 0;
            existing.evidence.observed = Some(memory);
            existing.evidence.baseline = Some(baseline);
            existing.evidence.rate_bytes_per_min = Some(rate);
            existing.evidence.sample_age_ms = 0;
            existing.evidence.trend = Trend::Rising;
            if existing.owner.is_none() {
                let subject = self.subject_for(key);
                if subject.attribution != Attribution::Unknown {
                    existing.owner = subject.owner.clone();
                    existing.subject = Some(subject);
                    existing.confidence = Confidence::Verified;
                }
            }
            if resumed {
                existing.transition = Transition::Escalation;
                existing = self.push_event(existing);
                emitted.push(existing.clone());
            }
            self.active.insert(warning_key, existing);
        }
    }

    fn subject_for(&self, key: ProcessKey) -> ProcessSubject {
        let (attribution, owner_uid, owner) = self.attribute(key);
        let snapshot = self.processes.get(&key).map(|track| &track.snapshot);
        ProcessSubject {
            key,
            name: snapshot.map(|snapshot| snapshot.name.clone()).unwrap_or_else(|| "process".to_owned()),
            ppid: snapshot.map(|snapshot| snapshot.ppid),
            uid: snapshot.map(|snapshot| snapshot.uid),
            owner_uid,
            owner,
            attribution,
        }
    }

    fn open_growth(&mut self, key: ProcessKey, now: u64, memory: u64, baseline: u64, rate: u64, emitted: &mut Vec<WarningView>) {
        if let Some(track) = self.processes.get_mut(&key) {
            track.low_growth_windows = 0;
        }
        self.open_process(key, now, RuleKind::ProcessMemoryGrowth, WarningKey::Growth(key), Evidence {
            metric: Metric::MemoryGrowth, observed: Some(memory), baseline: Some(baseline), rate_bytes_per_min: Some(rate),
            threshold: self.settings.growth_threshold_bytes_per_min, unit: Unit::BytesPerMinute, sample_age_ms: 0, trend: Trend::Rising,
        }, emitted);
    }

    fn open_process(&mut self, key: ProcessKey, now: u64, rule: RuleKind, warning_key: WarningKey, evidence: Evidence, emitted: &mut Vec<WarningView>) {
        let wall = self.last_wall_ms;
        let subject = self.subject_for(key);
        let id = self.episode_id(rule, &format!("{}-{}", key.pid, key.start), wall);
        let owner = subject.owner.clone();
        let warning = WarningView {
            id,
            rule,
            severity: Severity::Warning,
            status: WarningStatus::Active,
            transition: Transition::Opening,
            sequence: 0,
            opened_mono_ms: now,
            opened_wall_ms: wall,
            updated_mono_ms: now,
            updated_wall_ms: wall,
            duration_ms: 0,
            confidence: match subject.attribution {
                Attribution::RegisteredRoot | Attribution::VerifiedDescendant => Confidence::Verified,
                _ => Confidence::Partial,
            },
            stale: false,
            stale_for_ms: 0,
            subject: Some(subject),
            owner,
            evidence,
        };
        let event = self.push_event(warning);
        self.active.insert(warning_key, event.clone());
        emitted.push(event);
    }

    fn recover_growth(&mut self, key: ProcessKey, now: u64, memory: u64, baseline: u64, rate: u64, emitted: &mut Vec<WarningView>) {
        let wall = self.last_wall_ms;
        if let Some(mut existing) = self.active.remove(&WarningKey::Growth(key)) {
            existing.status = WarningStatus::Recovered;
            existing.transition = Transition::Recovery;
            existing.updated_mono_ms = now;
            existing.updated_wall_ms = wall;
            existing.duration_ms = now.saturating_sub(existing.opened_mono_ms);
            existing.stale = false;
            existing.stale_for_ms = 0;
            existing.evidence.observed = Some(memory);
            existing.evidence.baseline = Some(baseline);
            existing.evidence.rate_bytes_per_min = Some(rate);
            existing.evidence.sample_age_ms = 0;
            existing.evidence.trend = Trend::Stable;
            emitted.push(self.push_event(existing));
        }
    }

    fn growth_age(&self, key: ProcessKey, now: u64) -> u64 {
        self.active.get(&WarningKey::Growth(key)).map_or(0, |warning| now.saturating_sub(warning.updated_mono_ms))
    }

    fn check_missing_process_warnings(&mut self, now: u64, emitted: &mut Vec<WarningView>) {
        let missing: Vec<_> = self.active.iter().filter_map(|(key, warning)| {
            let age = now.saturating_sub(warning.updated_mono_ms);
            (key.process().is_some() && age >= self.settings.stale_after_ms).then_some((*key, age))
        }).collect();
        for (key, age) in missing {
            emitted.extend(self.mark_lost(key, age));
        }
    }

    fn active_growth(&self) -> Vec<ProcessKey> {
        self.active.keys().filter_map(|k| match k {
            WarningKey::Growth(key) => Some(*key),
            _ => None,
        }).collect()
    }

    /// Successful scans that never list the subject again close the episode without claiming recovery.
    fn end_departed_growth(&mut self, now: u64, emitted: &mut Vec<WarningView>) {
        for key in self.active_growth() {
            let departed = match self.processes.get(&key) {
                Some(track) => track.missing_since.is_some_and(|since| now.saturating_sub(since) > self.settings.process_retention_ms),
                None => self.scanning_since.is_some_and(|since| self.growth_age(key, now).min(now.saturating_sub(since)) > self.settings.process_retention_ms),
            };
            if !departed {
                continue;
            }
            let age = self.growth_age(key, now);
            if let Some(mut warning) = self.active.remove(&WarningKey::Growth(key)) {
                warning.status = WarningStatus::Ended;
                warning.transition = Transition::Ended;
                warning.duration_ms = now.saturating_sub(warning.opened_mono_ms);
                warning.stale = true;
                warning.stale_for_ms = age;
                warning.evidence.sample_age_ms = age;
                warning.evidence.trend = Trend::Unobserved;
                emitted.push(self.push_event(warning));
            }
        }
    }

    fn prune_processes(&mut self, now: u64) {
        let retention = self.settings.process_retention_ms;
        self.processes.retain(|_, track| track.missing_since.is_none_or(|since| now.saturating_sub(since) <= retention));
        if self.scanning_since.is_none_or(|since| now.saturating_sub(since) <= retention) {
            return;
        }
        self.collapse_departed_ancestors();
        let mut pending: Vec<ProcessKey> = self.processes.keys().copied().chain(self.active_growth()).collect();
        let mut reachable: HashSet<ProcessKey> = HashSet::with_capacity(pending.len());
        while let Some(key) = pending.pop() {
            if reachable.insert(key) {
                pending.extend(self.links.get(&key).copied());
            }
        }
        self.links.retain(|child, _| reachable.contains(child));
        let before = self.registrations.len();
        self.registrations.retain(|root, _| reachable.contains(root));
        if self.registrations.len() != before {
            self.revision = self.revision.saturating_add(1);
        }
    }

    /// Links past pruned processes to the nearest retained ancestor, so ancestry survives any
    /// number of exited generations without growing.
    fn collapse_departed_ancestors(&mut self) {
        let retained = |key: &ProcessKey| self.processes.contains_key(key) || self.registrations.contains_key(key) || self.active.contains_key(&WarningKey::Growth(*key));
        let departed: Vec<(ProcessKey, Option<ProcessKey>)> = self
            .links
            .iter()
            .filter(|(_, parent)| !retained(parent))
            .map(|(child, parent)| (*child, self.lineage(*parent).find(retained)))
            .collect();
        for (child, ancestor) in departed {
            match ancestor {
                Some(ancestor) => self.links.insert(child, ancestor),
                None => self.links.remove(&child),
            };
        }
    }

    pub fn active_warnings(&self, now: u64) -> Vec<WarningView> {
        let mut warnings: Vec<WarningView> = self
            .active
            .iter()
            .map(|(key, warning)| self.refresh_warning(key, warning.clone(), now))
            .collect();
        warnings.sort_by(|left, right| right.updated_mono_ms.cmp(&left.updated_mono_ms).then_with(|| left.id.cmp(&right.id)));
        warnings
    }

    fn refresh_warning(&self, key: &WarningKey, mut warning: WarningView, now: u64) -> WarningView {
        warning.duration_ms = now.saturating_sub(warning.opened_mono_ms);
        let age = match key {
            WarningKey::Growth(process) => self.growth_age(*process, now),
            WarningKey::AfterCompletion(_) => now.saturating_sub(warning.updated_mono_ms),
            WarningKey::HostPressure => now.saturating_sub(self.last_good_pressure_mono.unwrap_or(warning.updated_mono_ms)),
        };
        warning.stale = age >= self.settings.stale_after_ms;
        warning.stale_for_ms = if warning.stale { age } else { 0 };
        warning.evidence.sample_age_ms = age;
        warning
    }

    /// True when either required reader has produced no usable sample within the stale limit.
    pub fn evidence_stale(&self, now: u64) -> bool {
        [self.last_good_pressure_mono, self.last_process_scan_mono].into_iter().any(|sample| sample.is_none_or(|sample| now.saturating_sub(sample) >= self.settings.stale_after_ms))
    }

    pub fn coverage(&self, now: u64) -> CoverageView {
        let age = |sample: Option<u64>| sample.map_or(u64::MAX, |sample| now.saturating_sub(sample));
        CoverageView {
            process_age_ms: age(self.last_process_scan_mono),
            pressure_age_ms: age(self.last_pressure_read_mono),
            registrations: self.registrations.len() as u32,
            ..self.coverage.clone()
        }
    }

    pub fn status(&self, now_mono: u64, now_wall: u64) -> StatusSnapshot {
        let pressure = match self.pressure.clone() {
            Some(mut pressure) => {
                pressure.age_ms = now_mono.saturating_sub(pressure.observed_mono_ms);
                pressure.stale = pressure.age_ms >= self.settings.stale_after_ms;
                pressure
            }
            None => PressureView {
                level: PressureLevel::Unknown,
                total_bytes: 0,
                available_bytes: None,
                swap_in_bytes: None,
                swap_out_bytes: None,
                observed_mono_ms: 0,
                observed_wall_ms: 0,
                age_ms: u64::MAX,
                stale: true,
            },
        };
        let recent_events: Vec<WarningView> = self.journal.iter().rev().take(32).map(|entry| entry.warning.clone()).collect();
        StatusSnapshot {
            version: PROTOCOL_VERSION,
            boot_id: self.boot_id.clone(),
            host_id: self.host_id.clone(),
            mono_ms: now_mono,
            wall_ms: now_wall,
            pressure,
            stale: self.evidence_stale(now_mono),
            coverage: self.coverage(now_mono),
            active_warnings: self.active_warnings(now_mono),
            signals: self.signals.of_host(),
            recent_events,
        }
    }

    pub fn processes(&self, now_mono: u64) -> Vec<ProcessView> {
        let mut views: Vec<ProcessView> = self.processes.values().filter(|track| track.missing_since.is_none()).map(|track| self.process_view(track, now_mono)).collect();
        views.sort_by(|left, right| {
            let left_memory = left.footprint_bytes.or(left.resident_bytes).unwrap_or(0);
            let right_memory = right.footprint_bytes.or(right.resident_bytes).unwrap_or(0);
            right_memory.cmp(&left_memory).then_with(|| left.key.pid.cmp(&right.key.pid))
        });
        views
    }

    fn process_view(&self, track: &ProcessTrack, now_mono: u64) -> ProcessView {
        let key = track.snapshot.key();
        let (attribution, owner_uid, owner) = self.attribute(key);
        let age = now_mono.saturating_sub(track.last_seen_mono);
        ProcessView {
            key,
            ppid: track.snapshot.ppid,
            pgid: track.snapshot.pgid,
            uid: track.snapshot.uid,
            name: track.snapshot.name.clone(),
            footprint_bytes: track.snapshot.footprint_bytes,
            resident_bytes: track.snapshot.resident_bytes,
            peak_bytes: track.snapshot.peak_bytes,
            cpu_time_ns: track.snapshot.cpu_time_ns,
            cpu_percent: track.cpu_percent,
            owner_uid,
            owner,
            attribution,
            attribution_confidence: match attribution {
                Attribution::RegisteredRoot | Attribution::VerifiedDescendant => Some(Confidence::Verified),
                Attribution::Unknown => Some(Confidence::Unknown),
            },
            growth_bytes_per_min: track.last_growth_rate,
            signals: {
                let mut signals = self.signals.of_process(key);
                if let Some(reg) = self.registrations.get(&key) {
                    if let Some(work) = reg.workload.as_ref().filter(|w| w.state == WorkloadState::Running) {
                        if let Some(limit) = work.timeout_seconds {
                            let deadline = reg.registered_mono_ms.saturating_add(limit.saturating_mul(1000));
                            if track.last_seen_mono > deadline {
                                signals.push(Signal { kind: SignalKind::DeadlineExceeded, held_ms: track.last_seen_mono - deadline,
                                    observed: reg.progress_mono_ms.map(|last| track.last_seen_mono.saturating_sub(last)) });
                            }
                        }
                    }
                }
                signals
            },
            observed_age_ms: age,
            stale: age >= self.settings.stale_after_ms,
        }
    }

    pub fn explain(&self, pid: u32, now_mono: u64) -> Option<ProcessView> {
        self.live(pid).map(|track| self.process_view(track, now_mono))
    }

    fn live(&self, pid: u32) -> Option<&ProcessTrack> {
        self.processes.values().find(|track| track.snapshot.pid == pid && track.missing_since.is_none())
    }

    /// The retained events, limited to those that concerned `recipient` when given.
    pub fn journal(&self, recipient: Option<ProcessKey>) -> Vec<WarningView> {
        self.events_since(0, recipient)
    }

    fn events_since(&self, after: u64, recipient: Option<ProcessKey>) -> Vec<WarningView> {
        self.journal
            .iter()
            .filter(|entry| entry.warning.sequence > after && (entry.warning.subject.is_none() || recipient.is_none_or(|key| entry.recipients.contains(&key))))
            .map(|entry| entry.warning.clone())
            .collect()
    }

    /// Returns the events after a cursor, or the oldest replayable sequence when the cursor
    /// predates the journal or was issued by another one.
    pub fn events_after(&self, after: u64, recipient: Option<ProcessKey>) -> Result<Vec<WarningView>, u64> {
        let after = self.resumed.filter(|(before, _)| *before == after).map_or(after, |(_, start)| start);
        let continuous = after == self.cursor() || self.journal.iter().any(|entry| entry.warning.sequence == after || entry.warning.sequence == after.saturating_add(1));
        if !continuous {
            return Err(self.journal.front().map_or(self.next_sequence, |entry| entry.warning.sequence));
        }
        Ok(self.events_since(after, recipient))
    }

    pub fn note_skipped_tick(&mut self) {
        self.coverage.skipped_ticks = self.coverage.skipped_ticks.saturating_add(1);
    }

    pub fn note_subscribers_dropped(&mut self, count: u64) {
        self.coverage.subscriber_dropped = self.coverage.subscriber_dropped.saturating_add(count);
    }

    pub fn registration(&self, pid: u32, start: Option<u64>) -> Option<&Registration> {
        self.registrations
            .values()
            .find(|registration| registration.root.pid == pid && start.is_none_or(|start| start == registration.root.start))
    }

    #[cfg(test)]
    pub fn live_key(&self, pid: u32) -> Option<ProcessKey> {
        self.live(pid).map(|track| track.snapshot.key())
    }

    /// Active episodes that concern `recipient`: host-wide ones, and those whose subject is the process or its descendant.
    pub fn warnings_for(&self, recipient: ProcessKey, now: u64) -> Vec<WarningView> {
        let mut warnings = self.active_warnings(now);
        warnings.retain(|warning| warning.subject.as_ref().is_none_or(|subject| self.descends_from(subject.key, recipient)));
        warnings
    }

    /// The nearest registered root that is the process or its ancestor.
    pub fn owning_registration(&self, key: ProcessKey) -> Option<&Registration> {
        self.lineage(key).find_map(|ancestor| self.registrations.get(&ancestor))
    }

    pub fn is_rooted_at(&self, pid: u32, root: ProcessKey) -> bool {
        self.live(pid).is_some_and(|track| self.descends_from(track.snapshot.key(), root))
    }

    fn descends_from(&self, key: ProcessKey, root: ProcessKey) -> bool {
        self.lineage(key).any(|ancestor| ancestor == root)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pressure(mono_ms: u64, level: PressureLevel) -> PressureReading {
        PressureReading {
            mono_ms,
            wall_ms: 1_700_000_000_000 + mono_ms,
            level,
            total_bytes: 16 * 1024 * 1024 * 1024,
            available_bytes: Some(8 * 1024 * 1024 * 1024),
            swap_in_bytes: Some(0),
            swap_out_bytes: Some(0),
        }
    }

    fn process(pid: u32, ppid: u32, start: u64, memory: u64) -> ProcessSnapshot {
        ProcessSnapshot {
            pid,
            ppid,
            pgid: pid,
            uid: 501,
            start,
            name: format!("p{pid}"),
            footprint_bytes: Some(memory),
            resident_bytes: Some(memory),
            peak_bytes: None,
            cpu_time_ns: Some(0),
            disk_read_bytes: None,
            disk_write_bytes: None,
        }
    }

    fn scan(mono_ms: u64, processes: Vec<ProcessSnapshot>) -> ProcessScan {
        ProcessScan {
            mono_ms,
            wall_ms: 1_700_000_000_000 + mono_ms,
            listed: processes.len() as u32,
            denied: 0,
            elapsed_ms: 1,
            processes,
            complete: true,
        }
    }

    fn owner(run: &str) -> Owner {
        Owner { run_id: Some(run.to_owned()), agent: Some("worker".to_owned()), repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }
    }

    #[test]
    fn critical_pressure_opens_immediately_stays_active_through_unknown_and_recovers_only_after_sustained_normal() {
        let mut tracker = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), Some("host".to_owned()));
        let events = tracker.observe_pressure(pressure(0, PressureLevel::Critical));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].rule, RuleKind::HostPressureCritical);
        assert_eq!(events[0].transition, Transition::Opening);
        assert_eq!(events[0].severity, Severity::Critical);
        assert_eq!(events[0].owner, None);
        assert!(tracker.observe_pressure(pressure(1_000, PressureLevel::Critical)).is_empty());
        let active = tracker.active_warnings(1_000);
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].id, events[0].id);

        let unknown = tracker.observe_pressure(pressure(3_000, PressureLevel::Unknown));
        assert_eq!(unknown.len(), 1);
        assert_eq!(unknown[0].transition, Transition::Lost);
        assert!(unknown[0].stale);
        assert!(tracker.observe_pressure(pressure(4_000, PressureLevel::Unknown)).is_empty());
        let active = tracker.active_warnings(4_000);
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].sequence, unknown[0].sequence);
        assert!(active[0].stale);

        assert!(tracker.observe_pressure(pressure(4_000, PressureLevel::Normal)).is_empty());
        assert!(tracker.observe_pressure(pressure(5_000, PressureLevel::Normal)).is_empty());
        let recovery = tracker.observe_pressure(pressure(7_000, PressureLevel::Normal));
        assert_eq!(recovery.len(), 1);
        assert_eq!(recovery[0].transition, Transition::Recovery);
        assert_eq!(recovery[0].status, WarningStatus::Recovered);
        assert_eq!(recovery[0].id, events[0].id);
        assert!(tracker.active_warnings(7_000).is_empty());
    }

    #[test]
    fn missing_pressure_observation_never_recovers_and_emits_lost_once() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let opening = tracker.observe_pressure(pressure(0, PressureLevel::Critical));
        assert_eq!(opening.len(), 1);
        assert!(tracker.note_pressure_failure(1_900).is_empty());
        let lost = tracker.note_pressure_failure(2_000);
        assert_eq!(lost.len(), 1);
        assert_eq!(lost[0].transition, Transition::Lost);
        assert!(tracker.note_pressure_failure(2_500).is_empty());
        let status = tracker.status(2_500, 1_700_000_002_500);
        assert_eq!(status.active_warnings.len(), 1);
        assert!(status.active_warnings[0].stale);
        assert_eq!(status.coverage.pressure_failures, 3);
    }

    #[test]
    fn sustained_growth_opens_once_after_consecutive_windows_and_recovers_after_sustained_calm() {
        let mut tracker = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), None);
        let root = process(100, 1, 10, 500);
        let child = process(101, 100, 20, 1_000);
        assert!(tracker.observe_processes(&scan(0, vec![root.clone(), child.clone()])).is_empty());
        tracker.register(ProcessKey { pid: 100, start: 10 }, Some(owner("run-1")), 0, 1_700_000_000_000).unwrap();

        let mut events = Vec::new();
        let mut memory = 1_000u64;
        for tick in 1..=3 {
            memory += 100;
            let now = tick * 1_000;
            let mut root_now = root.clone();
            root_now.ppid = 1;
            events.extend(tracker.observe_processes(&scan(now, vec![root_now, process(101, 100, 20, memory)])));
        }
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].rule, RuleKind::ProcessMemoryGrowth);
        assert_eq!(events[0].transition, Transition::Opening);
        let subject = events[0].subject.as_ref().unwrap();
        assert_eq!(subject.key, ProcessKey { pid: 101, start: 20 });
        assert_eq!(subject.attribution, Attribution::VerifiedDescendant);
        assert_eq!(events[0].owner.as_ref().unwrap().run_id.as_deref(), Some("run-1"));
        assert!(tracker.observe_processes(&scan(4_000, vec![root.clone(), process(101, 100, 20, memory)])).is_empty());
        let calm = tracker.observe_processes(&scan(5_000, vec![root.clone(), process(101, 100, 20, memory)]));
        assert_eq!(calm.len(), 1);
        assert_eq!(calm[0].transition, Transition::Recovery);
        assert_eq!(calm[0].id, events[0].id);
        assert!(tracker.active_warnings(5_000).is_empty());
    }

    #[test]
    fn growth_windows_reset_after_a_scan_gap_and_pid_reuse_does_not_inherit_ownership() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        assert!(tracker.observe_processes(&scan(0, vec![root.clone()])).is_empty());
        tracker.register(ProcessKey { pid: 100, start: 10 }, Some(owner("run-1")), 0, 0).unwrap();
        let mut memory = 1_000;
        for tick in 1..=2 {
            memory += 100;
            assert!(tracker.observe_processes(&scan(tick * 1_000, vec![process(101, 100, 20, memory)])).is_empty());
        }
        memory += 100;
        let now = 7_000;
        assert!(tracker.observe_processes(&scan(now, vec![process(101, 100, 20, memory)])).is_empty());
        memory += 100;
        assert!(tracker.observe_processes(&scan(now + 1_000, vec![process(101, 100, 20, memory)])).is_empty());

        let reused = scan(now + 2_000, vec![process(100, 1, 11, 500)]);
        assert!(tracker.observe_processes(&reused).is_empty());
        let view = tracker.explain(100, now + 2_000).unwrap();
        assert_eq!(view.key, ProcessKey { pid: 100, start: 11 });
        assert_eq!(view.attribution, Attribution::Unknown);
        assert!(view.owner.is_none());
    }

    #[test]
    fn missing_process_marks_growth_lost_without_claiming_recovery() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        assert!(tracker.observe_processes(&scan(0, vec![root.clone(), process(101, 100, 20, 1_000)])).is_empty());
        let mut memory = 1_000;
        for tick in 1..=3 {
            memory += 100;
            tracker.observe_processes(&scan(tick * 1_000, vec![root.clone(), process(101, 100, 20, memory)]));
        }
        assert_eq!(tracker.active_warnings(3_000).len(), 1);
        let missing = tracker.observe_processes(&scan(6_000, vec![root.clone()]));
        assert_eq!(missing.len(), 1);
        assert_eq!(missing[0].transition, Transition::Lost);
        assert!(missing[0].stale);
        let active = tracker.active_warnings(6_000);
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].status, WarningStatus::Active);
        assert_eq!(active[0].evidence.trend, Trend::Unobserved);
    }

    #[test]
    fn journal_rotation_reports_gap_and_preserves_active_state() {
        let mut settings = RuleSettings::test();
        settings.journal_capacity = 2;
        let mut tracker = Tracker::new(settings, None, None);
        let first = tracker.observe_pressure(pressure(0, PressureLevel::Critical));
        assert_eq!(first.len(), 1);
        assert!(tracker.observe_pressure(pressure(3_000, PressureLevel::Normal)).is_empty());
        let recover = tracker.observe_pressure(pressure(6_000, PressureLevel::Normal));
        assert_eq!(recover.len(), 1);
        let care = tracker.observe_pressure(pressure(7_000, PressureLevel::Critical));
        assert_eq!(care.len(), 1);
        let retained = tracker.journal(None);
        assert_eq!(retained.len(), 2);
        assert_eq!(tracker.events_after(0, None), Err(retained[0].sequence));
        assert_eq!(tracker.events_after(retained[0].sequence, None), Ok(vec![retained[1].clone()]));
        assert_eq!(tracker.active_warnings(7_000).len(), 1);
    }

    #[test]
    fn early_parent_exit_reparenting_keeps_verified_owner_and_nested_registration_wins_nearest_root() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        let child = process(101, 100, 20, 1_000);
        let grandchild = process(102, 101, 30, 1_000);
        assert!(tracker.observe_processes(&scan(0, vec![root, child.clone(), grandchild.clone()])).is_empty());
        tracker.register(ProcessKey { pid: 100, start: 10 }, Some(owner("run-1")), 0, 0).unwrap();
        assert_eq!(tracker.attribute(ProcessKey { pid: 102, start: 30 }).0, Attribution::VerifiedDescendant);
        assert_eq!(tracker.owning_registration(ProcessKey { pid: 102, start: 30 }).unwrap().root, ProcessKey { pid: 100, start: 10 });

        let mut reparented = grandchild.clone();
        reparented.ppid = 1;
        assert!(tracker.observe_processes(&scan(1_000, vec![child, reparented.clone()])).is_empty());
        let (attribution, _, owner_value) = tracker.attribute(ProcessKey { pid: 102, start: 30 });
        assert_eq!(attribution, Attribution::VerifiedDescendant);
        assert_eq!(owner_value.unwrap().run_id.as_deref(), Some("run-1"));

        tracker.register(ProcessKey { pid: 101, start: 20 }, Some(owner("run-2")), 1_000, 0).unwrap();
        let (attribution, _, owner_value) = tracker.attribute(ProcessKey { pid: 102, start: 30 });
        assert_eq!(attribution, Attribution::VerifiedDescendant);
        assert_eq!(owner_value.unwrap().run_id.as_deref(), Some("run-2"));

        assert!(tracker.observe_processes(&scan(2_000, vec![process(102, 1, 30, 1_000)])).is_empty());
        assert_eq!(tracker.explain(102, 2_000).unwrap().attribution, Attribution::VerifiedDescendant);
    }

    #[test]
    fn two_simultaneous_runs_charge_each_child_once_and_unverified_processes_stay_unowned() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root_a = process(100, 1, 10, 500);
        let root_b = process(200, 1, 10, 500);
        let child_a = process(101, 100, 20, 1_000);
        let child_b = process(201, 200, 20, 1_000);
        let stranger = process(300, 1, 20, 1_000);
        assert!(tracker.observe_processes(&scan(0, vec![root_a, root_b, child_a, child_b, stranger])).is_empty());
        tracker.register(ProcessKey { pid: 100, start: 10 }, Some(owner("run-a")), 0, 0).unwrap();
        tracker.register(ProcessKey { pid: 200, start: 10 }, Some(owner("run-b")), 0, 0).unwrap();
        let views = tracker.processes(1_000);
        let a = views.iter().find(|view| view.key.pid == 101).unwrap();
        let b = views.iter().find(|view| view.key.pid == 201).unwrap();
        let unowned = views.iter().find(|view| view.key.pid == 300).unwrap();
        assert_eq!(a.owner.as_ref().unwrap().run_id.as_deref(), Some("run-a"));
        assert_eq!(b.owner.as_ref().unwrap().run_id.as_deref(), Some("run-b"));
        assert_eq!(unowned.attribution, Attribution::Unknown);
        assert!(unowned.owner.is_none());
        let memory_sum: u64 = views.iter().map(|view| view.footprint_bytes.unwrap()).sum();
        assert_eq!(memory_sum, 4_000);
    }

    #[test]
    fn growth_below_threshold_or_broken_sequence_never_opens_and_cpu_regression_clears_rate() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        assert!(tracker.observe_processes(&scan(0, vec![root.clone(), process(101, 100, 20, 1_000)])).is_empty());
        let mut memory = 1_000;
        for tick in 1..=2 {
            memory += 100;
            assert!(tracker.observe_processes(&scan(tick * 1_000, vec![root.clone(), process(101, 100, 20, memory)])).is_empty());
        }
        let calm = tracker.observe_processes(&scan(3_000, vec![root.clone(), process(101, 100, 20, memory)]));
        assert!(calm.is_empty());
        memory += 100;
        assert!(tracker.observe_processes(&scan(4_000, vec![root.clone(), process(101, 100, 20, memory)])).is_empty());
        memory += 100;
        assert!(tracker.observe_processes(&scan(5_000, vec![root.clone(), process(101, 100, 20, memory)])).is_empty());
        assert!(tracker.observe_processes(&scan(6_000, vec![root.clone(), process(101, 100, 20, memory)])).is_empty());
        assert!(tracker.active_warnings(6_000).is_empty());
        let views = tracker.processes(6_000);
        assert!(views.iter().all(|view| view.key.pid != 101 || view.growth_bytes_per_min.is_some()));

        let mut before = process(101, 100, 20, memory);
        before.cpu_time_ns = Some(5_000_000);
        assert!(tracker.observe_processes(&scan(7_000, vec![root.clone(), before])).is_empty());
        let mut regressed = process(101, 100, 20, memory);
        regressed.cpu_time_ns = Some(1_000_000);
        assert!(tracker.observe_processes(&scan(8_000, vec![root.clone(), regressed])).is_empty());
        let view = tracker.explain(101, 8_000).unwrap();
        assert!(view.cpu_percent.is_none());
    }

    #[test]
    fn permission_loss_reports_coverage_and_marks_active_growth_lost_without_recovery() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        let mut memory = 1_000;
        assert!(tracker.observe_processes(&scan(0, vec![root.clone(), process(101, 100, 20, memory)])).is_empty());
        for tick in 1..=3 {
            memory += 100;
            tracker.observe_processes(&scan(tick * 1_000, vec![root.clone(), process(101, 100, 20, memory)]));
        }
        assert_eq!(tracker.active_warnings(3_000).len(), 1);
        let mut partial = scan(4_000, vec![root.clone()]);
        partial.listed = 2;
        partial.denied = 1;
        partial.complete = false;
        let events = tracker.observe_processes(&partial);
        assert!(events.is_empty());
        let mut partial_late = scan(5_500, vec![root]);
        partial_late.listed = 2;
        partial_late.denied = 1;
        partial_late.complete = false;
        let events = tracker.observe_processes(&partial_late);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].transition, Transition::Lost);
        let status = tracker.status(5_500, 1_700_000_005_500);
        assert_eq!(status.coverage.processes_listed, 2);
        assert_eq!(status.coverage.processes_observed, 1);
        assert_eq!(status.coverage.processes_denied, 1);
        assert_eq!(status.active_warnings.len(), 1);
        assert!(status.active_warnings[0].stale);
        assert_eq!(status.active_warnings[0].status, WarningStatus::Active);
    }

    #[test]
    fn cursor_replay_is_idempotent_and_exposes_gap_only_after_rotation() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let opening = tracker.observe_pressure(pressure(0, PressureLevel::Critical));
        assert_eq!(opening.len(), 1);
        let lost = tracker.observe_pressure(pressure(3_000, PressureLevel::Unknown));
        assert_eq!(lost.len(), 1);
        let events = tracker.events_after(opening[0].sequence, None).unwrap();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].sequence, lost[0].sequence);
        assert_eq!(tracker.events_after(opening[0].sequence, None), Ok(events));
        assert_eq!(tracker.events_after(lost[0].sequence, None), Ok(Vec::new()));
        assert_eq!(tracker.events_after(lost[0].sequence + 1, None), Err(opening[0].sequence));

        let mut next_boot = Tracker::new(RuleSettings::test(), None, None);
        next_boot.begin_journal_at(1_700_000_000_000);
        assert_eq!(next_boot.events_after(lost[0].sequence, None), Err(1_700_000_000_000_000));
        assert_eq!(next_boot.events_after(next_boot.cursor(), None), Ok(Vec::new()));
    }

    #[test]
    fn a_cursor_for_an_event_lost_in_a_crash_reads_as_a_gap_and_saved_cursors_still_resume() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        tracker.begin_journal_at(1_000);
        let saved = tracker.checkpoint();
        let saved_cursor = tracker.cursor();
        let unsaved = tracker.observe_pressure(pressure(0, PressureLevel::Critical)).remove(0);

        let mut restarted = Tracker::new(RuleSettings::test(), None, None);
        restarted.restore_checkpoint(saved);
        restarted.begin_journal_at(1_000);
        assert_eq!(restarted.events_after(saved_cursor, None), Ok(Vec::new()));
        let opening = restarted.observe_pressure(pressure(5_000, PressureLevel::Critical)).remove(0);
        assert_ne!(opening.id, unsaved.id);
        assert_eq!(restarted.events_after(unsaved.sequence, None), Err(opening.sequence));
        assert_eq!(restarted.events_after(saved_cursor, None), Ok(vec![opening]));
    }

    #[test]
    fn two_starts_from_one_checkpoint_never_share_a_sequence() {
        let start = 1_700_000_000_000;
        let mut first = Tracker::new(RuleSettings::test(), None, None);
        first.begin_journal_at(start);
        let saved = first.checkpoint();
        let mut openings = [60_000, 120_000].map(|elapsed| {
            let mut tracker = Tracker::new(RuleSettings::test(), None, None);
            tracker.restore_checkpoint(saved.clone());
            tracker.begin_journal_at(start + elapsed);
            let opening = tracker.observe_pressure(pressure(elapsed, PressureLevel::Critical)).remove(0);
            (tracker, opening)
        });
        let unsaved = openings[0].1.sequence;
        let (last, opening) = &mut openings[1];
        assert_eq!(last.events_after(unsaved, None), Err(opening.sequence));
    }

    #[test]
    fn a_root_missed_by_the_first_scan_after_a_restart_stays_registered() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        tracker.observe_processes(&scan(0, vec![root.clone()]));
        tracker.register(root.key(), Some(owner("run-1")), 0, 0).unwrap();
        let mut restarted = Tracker::new(RuleSettings::test(), None, None);
        restarted.restore_checkpoint(tracker.checkpoint());
        restarted.observe_processes(&scan(1_000, Vec::new()));
        restarted.observe_processes(&scan(2_000, vec![root.clone()]));
        assert_eq!(restarted.explain(100, 2_000).unwrap().attribution, Attribution::RegisteredRoot);
    }

    #[test]
    fn a_launcher_missed_by_the_opening_scan_still_replays_the_event() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let launcher = process(100, 1, 10, 500);
        let start = tracker.cursor();
        for tick in 0..=3 {
            let mut listed = vec![process(101, 100, 20, 1_000 + tick * 100)];
            if tick < 3 {
                listed.push(launcher.clone());
            }
            tracker.observe_processes(&scan(tick * 1_000, listed));
        }
        tracker.observe_processes(&scan(4_000, vec![launcher, process(101, 100, 20, 1_300)]));
        assert_eq!(tracker.events_after(start, tracker.live_key(100)).unwrap().len(), 1);
    }

    #[test]
    fn an_unregistered_harness_learns_which_registration_owns_it() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        tracker.observe_processes(&scan(0, vec![root.clone(), process(101, 100, 20, 500), process(200, 1, 10, 500)]));
        tracker.register(root.key(), Some(owner("run-1")), 0, 0).unwrap();
        let owning = |pid| tracker.owning_registration(tracker.live_key(pid).unwrap()).map(|registration| registration.root);
        assert_eq!([100, 101, 200].map(owning), [Some(root.key()), Some(root.key()), None]);
    }

    #[test]
    fn an_episode_that_ended_before_the_owner_looked_is_replayed_only_to_its_ancestors() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let sessions = [process(100, 1, 10, 500), process(200, 1, 10, 500)];
        let start = tracker.cursor();
        for tick in 0..=3 {
            let mut listed = sessions.to_vec();
            listed.push(process(101, 100, 20, 1_000 + tick * 100));
            tracker.observe_processes(&scan(tick * 1_000, listed));
        }
        for second in 4..=20 {
            tracker.observe_processes(&scan(second * 1_000, sessions.to_vec()));
        }
        let replayed = |pid| tracker.events_after(start, tracker.live_key(pid)).unwrap().iter().map(|event| event.transition).collect::<Vec<_>>();
        assert!(tracker.warnings_for(tracker.live_key(100).unwrap(), 20_000).is_empty());
        assert_eq!(replayed(100), [Transition::Opening, Transition::Lost, Transition::Ended]);
        assert_eq!(replayed(200), []);
    }

    #[test]
    fn reuse_of_an_exited_shell_pid_keeps_the_owner_of_its_live_child() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        tracker.observe_processes(&scan(0, vec![root.clone(), process(200, 100, 20, 500), process(300, 200, 30, 500)]));
        tracker.register(root.key(), Some(owner("run")), 0, 0).unwrap();
        tracker.observe_processes(&scan(1_000, vec![root.clone(), process(300, 1, 30, 500)]));
        tracker.observe_processes(&scan(2_000, vec![root, process(300, 1, 30, 500), process(200, 1, 90, 500)]));
        assert_eq!(tracker.explain(300, 2_000).unwrap().attribution, Attribution::VerifiedDescendant);
        assert_eq!(tracker.explain(200, 2_000).unwrap().attribution, Attribution::Unknown);
    }

    #[test]
    fn a_self_respawning_worker_keeps_its_owner_without_accumulating_links() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        tracker.observe_processes(&scan(0, vec![root.clone()]));
        tracker.register(root.key(), Some(owner("run")), 0, 0).unwrap();
        for generation in 1..=200u32 {
            let parent = if generation == 1 { 100 } else { 1_000 + generation - 1 };
            tracker.observe_processes(&scan(u64::from(generation) * 1_000, vec![process(1_000 + generation, parent, 10 + u64::from(generation), 500)]));
            assert_eq!(tracker.explain(1_000 + generation, 0).unwrap().attribution, Attribution::VerifiedDescendant, "generation {generation}");
        }
        assert!(tracker.links.len() < 20, "{} links retained", tracker.links.len());
    }

    #[test]
    fn unreadable_memory_neither_recovers_an_episode_nor_counts_as_calm() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        growing_child(&mut tracker, &root);
        let mut blind = process(101, 100, 20, 0);
        blind.footprint_bytes = None;
        blind.resident_bytes = None;
        for second in 4..=8 {
            tracker.observe_processes(&scan(second * 1_000, vec![root.clone(), blind.clone()]));
        }
        tracker.observe_processes(&scan(9_000, vec![root.clone(), process(101, 100, 20, 1_300)]));
        let first_window = tracker.observe_processes(&scan(10_000, vec![root, process(101, 100, 20, 1_300)]));
        assert!(first_window.iter().all(|event| event.transition != Transition::Recovery));
        assert_eq!(tracker.active_warnings(10_000).len(), 1);
    }

    #[test]
    fn a_restart_waits_a_full_retention_period_before_ending_an_old_episode() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        growing_child(&mut tracker, &root);
        let mut restarted = Tracker::new(RuleSettings::test(), None, None);
        restarted.restore_checkpoint(tracker.checkpoint());
        let transitions = |events: Vec<WarningView>| events.iter().map(|event| event.transition).collect::<Vec<_>>();
        assert_eq!(transitions(restarted.observe_processes(&scan(60_000, vec![root.clone()]))), [Transition::Lost]);
        for second in 61..=70 {
            assert_eq!(transitions(restarted.observe_processes(&scan(second * 1_000, vec![root.clone()]))), []);
        }
        assert_eq!(transitions(restarted.observe_processes(&scan(71_000, vec![root]))), [Transition::Ended]);
    }

    #[test]
    fn memory_gained_during_a_scan_gap_is_not_reported_as_growth() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        tracker.observe_processes(&scan(0, vec![process(100, 1, 10, 1_000)]));
        tracker.observe_processes(&scan(10_000, vec![process(100, 1, 10, 900_000)]));
        tracker.observe_processes(&scan(11_000, vec![process(100, 1, 10, 900_000)]));
        assert_eq!(tracker.explain(100, 11_000).unwrap().growth_bytes_per_min, Some(0));
    }

    #[test]
    fn pressure_gap_requires_sustained_recovery_and_does_not_duplicate_active_episode() {
        let mut settings = RuleSettings::test();
        settings.gap_reset_ms = 4_000;
        let mut tracker = Tracker::new(settings, None, None);
        let opening = tracker.observe_pressure(pressure(0, PressureLevel::Critical));
        assert_eq!(opening.len(), 1);
        assert!(tracker.observe_pressure(pressure(10_000, PressureLevel::Critical)).is_empty());
        let active = tracker.active_warnings(10_000);
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].id, opening[0].id);
        assert!(tracker.observe_pressure(pressure(11_000, PressureLevel::Normal)).is_empty());
        assert_eq!(tracker.active_warnings(11_000).len(), 1);
        let recovery = tracker.observe_pressure(pressure(14_000, PressureLevel::Normal));
        assert_eq!(recovery.len(), 1);
        assert_eq!(recovery[0].id, opening[0].id);
        assert_eq!(recovery[0].transition, Transition::Recovery);
        assert!(tracker.active_warnings(14_000).is_empty());
    }

    #[test]
    fn registration_prunes_after_root_and_descendants_disappear() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        let child = process(101, 100, 20, 1_000);
        tracker.observe_processes(&scan(0, vec![root, child]));
        tracker.register(ProcessKey { pid: 100, start: 10 }, Some(owner("run-1")), 0, 0).unwrap();
        assert_eq!(tracker.status(0, 0).coverage.registrations, 1);
        tracker.observe_processes(&scan(1_000, vec![]));
        tracker.observe_processes(&scan(30_000, vec![]));
        assert_eq!(tracker.status(30_000, 0).coverage.registrations, 1, "one scan after a long gap does not prove absence");
        for mono_ms in [34_000, 38_000] {
            tracker.observe_processes(&scan(mono_ms, vec![]));
        }
        assert_eq!(tracker.status(38_000, 0).coverage.registrations, 0);
        assert!(tracker.processes(38_000).is_empty());
    }

    #[test]
    fn growth_recovery_requires_two_low_windows_and_rearms_cleanly() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        let mut memory = 1_000;
        tracker.observe_processes(&scan(0, vec![root.clone(), process(101, 100, 20, memory)]));
        for tick in 1..=3 {
            memory += 100;
            tracker.observe_processes(&scan(tick * 1_000, vec![root.clone(), process(101, 100, 20, memory)]));
        }
        assert_eq!(tracker.active_warnings(3_000).len(), 1);
        let first_low = tracker.observe_processes(&scan(4_000, vec![root.clone(), process(101, 100, 20, memory)]));
        assert!(first_low.is_empty());
        let second_low = tracker.observe_processes(&scan(5_000, vec![root.clone(), process(101, 100, 20, memory)]));
        assert_eq!(second_low.len(), 1);
        assert_eq!(second_low[0].transition, Transition::Recovery);
        for tick in 6..=8 {
            memory += 100;
            let events = tracker.observe_processes(&scan(tick * 1_000, vec![root.clone(), process(101, 100, 20, memory)]));
            if tick == 8 {
                assert_eq!(events.len(), 1);
                assert_eq!(events[0].transition, Transition::Opening);
                assert_ne!(events[0].id, second_low[0].id);
            } else {
                assert!(events.is_empty());
            }
        }
    }


    fn growing_child(tracker: &mut Tracker, root: &ProcessSnapshot) -> WarningView {
        let mut opened = Vec::new();
        for tick in 0..=3 {
            opened.extend(tracker.observe_processes(&scan(tick * 1_000, vec![root.clone(), process(101, 100, 20, 1_000 + tick * 100)])));
        }
        assert_eq!(opened.len(), 1);
        opened.remove(0)
    }

    #[test]
    fn unreadable_pressure_restarts_the_recovery_interval() {
        for unknown in [true, false] {
            let mut tracker = Tracker::new(RuleSettings::test(), None, None);
            tracker.observe_pressure(pressure(0, PressureLevel::Critical));
            assert!(tracker.observe_pressure(pressure(500, PressureLevel::Normal)).is_empty());
            if unknown {
                assert!(tracker.observe_pressure(pressure(1_500, PressureLevel::Unknown)).is_empty());
            } else {
                assert!(tracker.note_pressure_failure(1_500).is_empty());
            }
            assert!(tracker.observe_pressure(pressure(2_000, PressureLevel::Normal)).is_empty());
            assert!(tracker.observe_pressure(pressure(3_600, PressureLevel::Normal)).is_empty(), "unread interval counted toward recovery");
            let recovery = tracker.observe_pressure(pressure(5_000, PressureLevel::Normal));
            assert_eq!(recovery[0].transition, Transition::Recovery);
        }
    }

    #[test]
    fn each_loss_of_pressure_evidence_is_reported_and_resumption_escalates() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let id = tracker.observe_pressure(pressure(0, PressureLevel::Critical)).remove(0).id;
        for round in 0..2 {
            let start = round * 3_000;
            let lost = tracker.note_pressure_failure(start + 2_000);
            assert_eq!(lost.iter().map(|event| event.transition).collect::<Vec<_>>(), [Transition::Lost]);
            let resumed = tracker.observe_pressure(pressure(start + 3_000, PressureLevel::Critical));
            assert_eq!(resumed.iter().map(|event| (event.transition, event.id == id, event.stale)).collect::<Vec<_>>(), [(Transition::Escalation, true, false)]);
        }
    }

    #[test]
    fn a_recovering_critical_episode_is_not_stale_while_pressure_is_still_read() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        tracker.observe_pressure(pressure(0, PressureLevel::Critical));
        tracker.observe_pressure(pressure(1_500, PressureLevel::Normal));
        tracker.observe_pressure(pressure(3_000, PressureLevel::Normal));
        assert!(!tracker.active_warnings(3_000)[0].stale);
        assert!(tracker.active_warnings(5_000)[0].stale);
    }

    #[test]
    fn departed_subject_ends_its_episode_without_recovery() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        let opened = growing_child(&mut tracker, &root);
        let mut events = Vec::new();
        for now in (4_000..=20_000).step_by(1_000) {
            events.extend(tracker.observe_processes(&scan(now, vec![root.clone()])));
        }
        assert_eq!(events.iter().map(|event| (event.id == opened.id, event.transition, event.status)).collect::<Vec<_>>(), [(true, Transition::Lost, WarningStatus::Active), (true, Transition::Ended, WarningStatus::Ended)]);
        assert!(tracker.active_warnings(20_000).is_empty());
    }

    #[test]
    fn failed_scans_never_end_an_episode() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        growing_child(&mut tracker, &process(100, 1, 10, 500));
        let events: Vec<WarningView> = (4_000..=60_000).step_by(1_000).flat_map(|now| tracker.note_process_failure(now)).collect();
        assert_eq!(events.iter().map(|event| event.transition).collect::<Vec<_>>(), [Transition::Lost]);
        assert_eq!(tracker.active_warnings(60_000).len(), 1);
        assert!(tracker.evidence_stale(60_000));
    }

    #[test]
    fn growth_without_readable_memory_becomes_lost_even_though_the_process_is_listed() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        growing_child(&mut tracker, &root);
        let mut unreadable = process(101, 100, 20, 0);
        unreadable.footprint_bytes = None;
        unreadable.resident_bytes = None;
        let events: Vec<WarningView> = (4..=6).flat_map(|tick| tracker.observe_processes(&scan(tick * 1_000, vec![root.clone(), unreadable.clone()]))).collect();
        assert_eq!(events.iter().map(|event| event.transition).collect::<Vec<_>>(), [Transition::Lost]);
    }

    #[test]
    fn a_child_missed_by_one_scan_while_reparented_keeps_its_owner() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        tracker.observe_processes(&scan(0, vec![root.clone(), process(101, 100, 20, 1_000), process(102, 101, 30, 1_000)]));
        tracker.register(root.key(), Some(owner("run-1")), 0, 0).unwrap();
        tracker.observe_processes(&scan(1_000, vec![root.clone()]));
        tracker.observe_processes(&scan(2_000, vec![root, process(102, 1, 30, 1_000)]));
        assert_eq!(tracker.explain(102, 2_000).unwrap().owner.unwrap().run_id.as_deref(), Some("run-1"));
    }

    #[test]
    fn exited_roots_cannot_be_registered_and_do_not_vouch_for_a_reused_pid() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        let worker = process(101, 100, 20, 500);
        tracker.observe_processes(&scan(0, vec![root.clone(), worker.clone()]));
        assert!(tracker.is_rooted_at(101, root.key()));
        tracker.observe_processes(&scan(1_000, vec![process(101, 1, 25, 500)]));
        assert!(tracker.register(root.key(), Some(owner("run-1")), 1_000, 0).is_err());
        assert!(!tracker.is_rooted_at(101, root.key()));
        assert!(!tracker.is_rooted_at(100, root.key()));
    }

    #[test]
    fn a_privileged_worker_still_concerns_the_session_user_after_the_root_is_forgotten() {
        let mut tracker = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), None);
        let root = process(100, 1, 10, 500);
        let session_user = root.uid;
        let worker = |ppid: u32, memory: u64| ProcessSnapshot { uid: 0, ..process(101, ppid, 20, memory) };
        tracker.observe_processes(&scan(0, vec![root.clone(), worker(100, 1_000)]));
        tracker.register(root.key(), Some(owner("run-1")), 0, 0).unwrap();
        let mut restored = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), None);
        restored.restore_checkpoint(tracker.checkpoint());
        let events: Vec<WarningView> = (1..=5).flat_map(|tick| restored.observe_processes(&scan(tick * 1_000, vec![worker(1, tick * 1_000_000)]))).collect();
        let subject = events.iter().find_map(|event| event.subject.clone()).unwrap();
        assert_eq!((subject.uid, subject.owner_uid), (Some(0), Some(session_user)));
    }

    #[test]
    fn restart_keeps_the_owner_of_a_worker_reparented_before_or_during_the_outage() {
        let mut tracker = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), None);
        let root = process(100, 1, 10, 500);
        tracker.observe_processes(&scan(0, vec![root.clone(), process(101, 100, 20, 1_000), process(102, 101, 30, 1_000), process(300, 1, 5, 1)]));
        tracker.register(root.key(), Some(owner("run-1")), 0, 0).unwrap();
        let checkpoint = tracker.checkpoint();
        assert_eq!(checkpoint.links.len(), 2, "only ancestry below a registered root is stored");

        let mut restored = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), None);
        restored.restore_checkpoint(checkpoint);
        restored.observe_processes(&scan(5_000, vec![process(102, 1, 30, 1_000), process(101, 1, 40, 1_000)]));
        assert_eq!(restored.explain(102, 5_000).unwrap().owner.unwrap().run_id.as_deref(), Some("run-1"));
        assert_eq!(restored.explain(101, 5_000).unwrap().attribution, Attribution::Unknown, "a reused pid inherited an owner");
    }

    #[test]
    fn registering_after_the_opening_attributes_the_open_episode() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let root = process(100, 1, 10, 500);
        assert!(growing_child(&mut tracker, &root).owner.is_none());
        tracker.register(root.key(), Some(owner("run-1")), 3_000, 0).unwrap();
        tracker.observe_processes(&scan(3_500, vec![root, process(101, 100, 20, 1_400)]));
        let active = tracker.active_warnings(3_500).remove(0);
        assert_eq!(active.owner.unwrap().run_id.as_deref(), Some("run-1"));
        assert_eq!(active.confidence, Confidence::Verified);
    }

    #[test]
    fn process_scoped_warnings_reach_ancestors_and_exclude_unrelated_sessions() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let others = [process(50, 1, 5, 1), process(100, 50, 10, 500), process(200, 50, 10, 500)];
        for tick in 0..=3 {
            let mut listed = others.to_vec();
            listed.push(process(101, 100, 20, 1_000 + tick * 100));
            tracker.observe_processes(&scan(tick * 1_000, listed));
        }
        let concerned = |tracker: &Tracker, pid| tracker.warnings_for(tracker.live_key(pid).unwrap(), 3_000).len();
        assert_eq!([50, 100, 101, 200].map(|pid| concerned(&tracker, pid)), [1, 1, 1, 0]);
        tracker.observe_pressure(pressure(3_000, PressureLevel::Critical));
        assert_eq!([100, 200].map(|pid| concerned(&tracker, pid)), [2, 1]);
    }

    #[test]
    fn registration_capacity_is_bounded_and_refuses_explicitly() {
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let roots: Vec<ProcessSnapshot> = (0..=MAX_REGISTRATIONS as u32).map(|index| process(1_000 + index, 1, 10, 1)).collect();
        tracker.observe_processes(&scan(0, roots.clone()));
        for root in &roots[..MAX_REGISTRATIONS] {
            tracker.register(root.key(), None, 0, 0).unwrap();
        }
        assert!(tracker.register(roots[MAX_REGISTRATIONS].key(), None, 0, 0).is_err());
        assert!(tracker.register(roots[0].key(), Some(owner("run-1")), 0, 0).is_ok());
    }
}
