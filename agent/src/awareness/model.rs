use super::host::HostReading;
use deser::{Deserialize, Serialize};

pub const PROTOCOL_VERSION: u32 = 1;
pub const MAX_LABEL_BYTES: usize = 128;
pub const MAX_NAME_BYTES: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum PressureLevel {
    Normal,
    Warn,
    Critical,
    Unknown,
}

impl PressureLevel {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Normal => "normal",
            Self::Warn => "warn",
            Self::Critical => "critical",
            Self::Unknown => "unknown",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Severity {
    Warning,
    Critical,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum RuleKind {
    HostPressureCritical,
    ProcessMemoryGrowth,
    ActiveAfterCompletion,
}

impl RuleKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::HostPressureCritical => "host_pressure_critical",
            Self::ProcessMemoryGrowth => "process_memory_growth",
            Self::ActiveAfterCompletion => "active_after_completion",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum WarningStatus {
    Active,
    Recovered,
    /// The subject left observation while the episode was open; nothing shows that it recovered.
    Ended,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Transition {
    Opening,
    Escalation,
    Recovery,
    Lost,
    Ended,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Confidence {
    Verified,
    Host,
    Partial,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Metric {
    MemoryPressure,
    MemoryGrowth,
    ProcessMemory,
}

impl Metric {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::MemoryPressure => "memory_pressure",
            Self::MemoryGrowth => "memory_growth",
            Self::ProcessMemory => "process_memory",
        }
    }
}

/// The unit of `Evidence::threshold`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Unit {
    KernelLevel,
    BytesPerMinute,
    Bytes,
}

impl Unit {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::KernelLevel => "kernel_level",
            Self::BytesPerMinute => "bytes_per_minute",
            Self::Bytes => "bytes",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Trend {
    Critical,
    Rising,
    Stable,
    Recovered,
    Unobserved,
}

impl Trend {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Critical => "critical",
            Self::Rising => "rising",
            Self::Stable => "stable",
            Self::Recovered => "recovered",
            Self::Unobserved => "unobserved",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MemorySource {
    Footprint,
    Resident,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ProcessKey {
    pub pid: u32,
    pub start: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[deser(deny_unknown_fields)]
pub struct Owner {
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub run_id: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub agent: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub repo: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub worktree: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub branch: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub campaign: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub session: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub parent: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub lane: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub coordinator: Option<String>,
}

impl Owner {
    pub fn sanitize(mut self) -> Self {
        self.run_id = bounded_label(self.run_id);
        self.agent = bounded_label(self.agent);
        self.repo = bounded_label(self.repo);
        self.worktree = bounded_label(self.worktree);
        self.branch = bounded_label(self.branch);
        self.campaign = bounded_label(self.campaign);
        self.session = bounded_label(self.session);
        self.parent = bounded_label(self.parent);
        self.lane = bounded_label(self.lane);
        self.coordinator = bounded_label(self.coordinator);
        self
    }

    pub fn is_empty(&self) -> bool {
        self.run_id.is_none()
            && self.agent.is_none()
            && self.repo.is_none()
            && self.worktree.is_none()
            && self.branch.is_none()
            && self.campaign.is_none()
            && self.session.is_none()
            && self.parent.is_none()
            && self.lane.is_none()
            && self.coordinator.is_none()
    }
}

pub fn bounded_label(value: Option<String>) -> Option<String> {
    let value = value?;
    let cleaned: String = value
        .chars()
        .filter(|character| !character.is_control())
        .collect();
    let cleaned = cleaned[..cleaned.floor_char_boundary(MAX_LABEL_BYTES)].trim();
    (!cleaned.is_empty()).then(|| cleaned.to_owned())
}

pub fn bounded_name(value: &str) -> String {
    let base = value.rsplit('/').next().unwrap_or(value);
    base.chars()
        .filter(|character| !character.is_control())
        .take(MAX_NAME_BYTES)
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[deser(deny_unknown_fields)]
pub struct RegistrationInput {
    pub pid: u32,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub start: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub owner: Option<Owner>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum WorkloadState {
    Running,
    Completed,
    TimedOut,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[deser(deny_unknown_fields)]
pub struct Workload {
    pub state: WorkloadState,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub timeout_seconds: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub output_bytes: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Registration {
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub workload: Option<Workload>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub progress_mono_ms: Option<u64>,
    pub root: ProcessKey,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub uid: Option<u32>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub owner: Option<Owner>,
    pub registered_mono_ms: u64,
    pub registered_wall_ms: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Attribution {
    RegisteredRoot,
    VerifiedDescendant,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessSnapshot {
    pub pid: u32,
    pub ppid: u32,
    pub pgid: u32,
    pub uid: u32,
    pub start: u64,
    pub name: String,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub footprint_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub resident_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub peak_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub cpu_time_ns: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub disk_read_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub disk_write_bytes: Option<u64>,
}

impl ProcessSnapshot {
    pub fn key(&self) -> ProcessKey {
        ProcessKey { pid: self.pid, start: self.start }
    }

    pub fn memory(&self) -> Option<(u64, MemorySource)> {
        match self.footprint_bytes {
            Some(value) => Some((value, MemorySource::Footprint)),
            None => self.resident_bytes.map(|value| (value, MemorySource::Resident)),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProcessScan {
    pub mono_ms: u64,
    pub wall_ms: u64,
    pub listed: u32,
    pub denied: u32,
    pub elapsed_ms: u64,
    pub processes: Vec<ProcessSnapshot>,
    pub complete: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PressureView {
    pub level: PressureLevel,
    pub total_bytes: u64,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub available_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub swap_in_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub swap_out_bytes: Option<u64>,
    pub observed_mono_ms: u64,
    pub observed_wall_ms: u64,
    pub age_ms: u64,
    pub stale: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CoverageView {
    pub processes_listed: u32,
    pub processes_observed: u32,
    pub processes_denied: u32,
    pub processes_attributed: u32,
    pub registrations: u32,
    pub process_scan_ms: u64,
    pub process_age_ms: u64,
    pub pressure_age_ms: u64,
    pub process_scans: u64,
    pub process_failures: u64,
    pub pressure_reads: u64,
    pub pressure_failures: u64,
    pub journal_dropped: u64,
    pub subscriber_dropped: u64,
    pub skipped_ticks: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Evidence {
    pub metric: Metric,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub observed: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub baseline: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub rate_bytes_per_min: Option<u64>,
    pub threshold: u64,
    pub unit: Unit,
    pub sample_age_ms: u64,
    pub trend: Trend,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessSubject {
    pub key: ProcessKey,
    pub name: String,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub ppid: Option<u32>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub uid: Option<u32>,
    /// The user whose registered session the process runs under.
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub owner_uid: Option<u32>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub owner: Option<Owner>,
    pub attribution: Attribution,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WarningView {
    pub id: String,
    pub rule: RuleKind,
    pub severity: Severity,
    pub status: WarningStatus,
    pub transition: Transition,
    pub sequence: u64,
    pub opened_mono_ms: u64,
    pub opened_wall_ms: u64,
    pub updated_mono_ms: u64,
    pub updated_wall_ms: u64,
    pub duration_ms: u64,
    pub confidence: Confidence,
    pub stale: bool,
    pub stale_for_ms: u64,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub subject: Option<ProcessSubject>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub owner: Option<Owner>,
    pub evidence: Evidence,
}

/// A diagnostic reading. It never becomes a warning, because each kind also describes healthy work.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum SignalKind {
    /// A registered run holds more than 15% of memory. `observed` is the sum in bytes.
    HeavyRun,
    /// A registered run has more than four live processes per CPU. `observed` is their number.
    CrowdedRun,
    /// One process uses at least 90% of a CPU. `observed` is the percentage.
    SustainedCpu,
    /// A process runs on after its registered root exited.
    OutlivedRun,
    DeadlineExceeded,
    /// The host swaps at least 512 MiB per minute under memory pressure. `observed` is the rate in bytes.
    SwapChurn,
}

impl SignalKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::HeavyRun => "heavy_run",
            Self::CrowdedRun => "crowded_run",
            Self::SustainedCpu => "sustained_cpu",
            Self::OutlivedRun => "outlived_run",
            Self::DeadlineExceeded => "deadline_exceeded",
            Self::SwapChurn => "swap_churn",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Signal {
    pub kind: SignalKind,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub observed: Option<u64>,
    pub held_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessView {
    pub key: ProcessKey,
    pub ppid: u32,
    pub pgid: u32,
    pub uid: u32,
    pub name: String,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub footprint_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub resident_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub peak_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub cpu_time_ns: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub cpu_percent: Option<u32>,
    /// The user whose registered session the process runs under.
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub owner_uid: Option<u32>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub owner: Option<Owner>,
    pub attribution: Attribution,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub attribution_confidence: Option<Confidence>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub growth_bytes_per_min: Option<u64>,
    #[deser(default, skip_serializing_if = Vec::is_empty)]
    pub signals: Vec<Signal>,
    pub observed_age_ms: u64,
    pub stale: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StatusSnapshot {
    pub version: u32,
    pub boot_id: Option<String>,
    pub host_id: Option<String>,
    pub mono_ms: u64,
    pub wall_ms: u64,
    pub pressure: PressureView,
    /// True when either required reader has produced no usable sample within the stale limit.
    pub stale: bool,
    pub coverage: CoverageView,
    pub active_warnings: Vec<WarningView>,
    #[deser(default, skip_serializing_if = Vec::is_empty)]
    pub signals: Vec<Signal>,
    pub recent_events: Vec<WarningView>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct AncestryLink {
    pub child: ProcessKey,
    pub parent: ProcessKey,
}

/// A journaled event and the live or registered processes whose tree it concerned at that time.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JournalEntry {
    pub warning: WarningView,
    pub recipients: Vec<ProcessKey>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[deser(deny_unknown_fields)]
pub struct Checkpoint {
    pub version: u32,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub boot_id: Option<String>,
    pub next_sequence: u64,
    pub episode_counter: u64,
    pub active: Vec<WarningView>,
    pub journal: Vec<JournalEntry>,
    pub registrations: Vec<Registration>,
    pub links: Vec<AncestryLink>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[deser(rename_all = "snake_case")]
pub enum Operation {
    Status,
    Ps,
    Warnings,
    Explain,
    Register,
    Unregister,
    Follow,
    Host,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[deser(deny_unknown_fields)]
pub struct Request {
    pub version: u32,
    pub op: Operation,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub pid: Option<u32>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub active: Option<bool>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub after: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub registration: Option<RegistrationInput>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub workload: Option<Workload>,
}

impl Request {
    pub fn new(op: Operation) -> Self {
        Self { version: PROTOCOL_VERSION, op, pid: None, active: None, after: None, registration: None, workload: None }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Response {
    pub version: u32,
    pub ok: bool,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub error: Option<String>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub status: Option<StatusSnapshot>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub processes: Option<Vec<ProcessView>>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub warnings: Option<Vec<WarningView>>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub event: Option<WarningView>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub registration: Option<Registration>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub gap_from_sequence: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub coverage: Option<CoverageView>,
    /// The newest journal sequence; a client resumes after it.
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub cursor: Option<u64>,
    /// Set on follow frames and warnings: whether the collector lacks a current pressure or process sample.
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub stale: Option<bool>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub host: Option<HostReading>,
}

impl Response {
    pub fn ok() -> Self {
        Self { version: PROTOCOL_VERSION, ok: true, error: None, status: None, processes: None, warnings: None, event: None, registration: None, gap_from_sequence: None, coverage: None, cursor: None, stale: None, host: None }
    }

    pub fn error(message: impl Into<String>) -> Self {
        Self { ok: false, error: Some(message.into()), ..Self::ok() }
    }
}

impl Severity {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Warning => "warning",
            Self::Critical => "critical",
        }
    }
}

impl WarningStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Active => "active",
            Self::Recovered => "recovered",
            Self::Ended => "ended",
        }
    }
}

impl Transition {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Opening => "opening",
            Self::Escalation => "escalation",
            Self::Recovery => "recovery",
            Self::Lost => "lost",
            Self::Ended => "ended",
        }
    }
}
