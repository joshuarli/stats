//! What the viewer currently knows, and whether it is still true.

use stats::awareness::model::{Attribution, Owner, PressureLevel, ProcessKey, ProcessView, RuleKind, Severity, StatusSnapshot, WarningStatus, WarningView};

use crate::host::{HostMetrics, MAX_AGE_MS};
use crate::{Poll, format};

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Grouping {
    Agent,
    Repo,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Group {
    pub name: String,
    pub count: usize,
    pub bytes: u64,
}

/// Whether the values on screen describe the host now.
#[derive(Debug, Clone, PartialEq)]
enum Connection {
    Waiting,
    Live,
    /// The newest pressure or process samples are old, by the collector's word or by waiting for its next reply.
    Stale,
    Disconnected { reason: String, since_ms: u64 },
}

pub struct WarningLine {
    pub title: String,
    pub value: String,
    pub detail: String,
    /// None for a closed episode.
    pub severity: Option<Severity>,
}

pub struct Model {
    pub host: HostMetrics,
    pub paused: bool,
    pub grouping: Grouping,
    /// The owner whose processes the memory list shows, or None for all.
    pub owner: Option<String>,
    pub selected: Option<ProcessKey>,
    /// The result of the last signal, shown until another process is selected.
    pub signal_result: Option<String>,
    connection: Connection,
    status: Option<StatusSnapshot>,
    /// The ages in `status` count from here.
    asked_ms: u64,
    processes: Vec<ProcessView>,
}

impl Default for Model {
    fn default() -> Self {
        Self { host: HostMetrics::default(), paused: false, grouping: Grouping::Agent, owner: None, selected: None, signal_result: None, connection: Connection::Waiting, status: None, asked_ms: 0, processes: Vec::new() }
    }
}

impl Model {
    pub fn apply(&mut self, poll: Result<Poll, String>, now_ms: u64) {
        match poll {
            Ok(poll) => {
                self.host.apply(poll.host, now_ms);
                self.connection = if poll.status.stale { Connection::Stale } else { Connection::Live };
                self.processes = if poll.status.stale { Vec::new() } else { poll.processes };
                self.status = Some(poll.status);
                self.asked_ms = poll.asked_ms;
            }
            Err(reason) => {
                let since_ms = match self.connection {
                    Connection::Disconnected { since_ms, .. } => since_ms,
                    _ => now_ms,
                };
                self.connection = Connection::Disconnected { reason, since_ms };
                self.host.clear();
                self.processes.clear();
            }
        }
        if !self.groups().iter().any(|group| Some(&group.name) == self.owner.as_ref()) {
            self.owner = None;
        }
    }

    /// Stops showing the last reply as current once it is too old. Call it before every drawing.
    pub fn expire(&mut self, now_ms: u64) {
        if self.connection == Connection::Live && self.sample_age(now_ms) >= MAX_AGE_MS {
            self.connection = Connection::Stale;
            self.host.clear();
            self.processes.clear();
        }
    }

    pub fn has_recent_processes(&self, now_ms: u64) -> bool {
        self.connection == Connection::Live && !self.processes.is_empty()
            && now_ms.checked_sub(self.asked_ms).is_some_and(|age| age < crate::host::SAMPLE_MS)
    }

    fn sample_age(&self, now_ms: u64) -> u64 {
        let reported = self.status.as_ref().map_or(0, |status| status.pressure.age_ms.max(status.coverage.process_age_ms));
        reported.saturating_add(now_ms.saturating_sub(self.asked_ms))
    }

    pub fn set_paused(&mut self, paused: bool) {
        self.paused = paused;
        self.connection = Connection::Waiting;
        self.status = None;
        self.processes.clear();
        self.host.clear();
    }

    pub fn toggle_grouping(&mut self) {
        self.grouping = if self.grouping == Grouping::Agent { Grouping::Repo } else { Grouping::Agent };
        self.owner = None;
    }

    /// Whether a problem could go unreported now, which the memory item must not hide behind a normal value.
    pub fn blind(&self) -> bool {
        self.connection != Connection::Live
    }

    /// The worst warning the collector currently reports.
    pub fn alert(&self) -> Option<Severity> {
        if matches!(self.connection, Connection::Disconnected { .. }) {
            return None;
        }
        self.status.as_ref()?.active_warnings.iter().map(|warning| warning.severity).max_by_key(|severity| *severity == Severity::Critical)
    }

    /// Zero-based position on the normal, warning and critical gauge.
    pub fn pressure_index(&self) -> Option<usize> {
        match self.status.as_ref().filter(|_| !self.blind())?.pressure.level {
            PressureLevel::Normal => Some(0),
            PressureLevel::Warn => Some(1),
            PressureLevel::Critical => Some(2),
            PressureLevel::Unknown => None,
        }
    }

    pub fn connection_text(&self, now_ms: u64) -> String {
        let age = self.sample_age(now_ms);
        match &self.connection {
            Connection::Waiting if self.paused => "Paused".to_owned(),
            Connection::Waiting => "Connecting".to_owned(),
            Connection::Live => format!("Live, {} old", format::age(age)),
            Connection::Stale if age == u64::MAX => "Stale, last sample unknown".to_owned(),
            Connection::Stale => format!("Stale, last sample {} ago", format::age(age)),
            Connection::Disconnected { since_ms, .. } => format!("Disconnected for {}", format::age(now_ms.saturating_sub(*since_ms))),
        }
    }

    pub fn disconnection_reason(&self) -> Option<&str> {
        match &self.connection {
            Connection::Disconnected { reason, .. } => Some(reason),
            _ => None,
        }
    }

    /// Active warnings first, the most severe on top, then the newest closed episodes.
    pub fn warnings(&self) -> Vec<WarningLine> {
        let Some(status) = &self.status else { return Vec::new() };
        let mut active: Vec<&WarningView> = status.active_warnings.iter().collect();
        active.sort_by_key(|warning| std::cmp::Reverse((warning.severity == Severity::Critical, warning.sequence)));
        let mut recent: Vec<&WarningView> = status.recent_events.iter().collect();
        recent.sort_by_key(|warning| std::cmp::Reverse(warning.sequence));
        let mut seen: Vec<&str> = active.iter().map(|warning| warning.id.as_str()).collect();
        let mut shown = active;
        for event in recent {
            if seen.contains(&event.id.as_str()) {
                continue;
            }
            seen.push(&event.id);
            // Its newest event may be an opening whose episode has since left the active list.
            if event.status != WarningStatus::Active {
                shown.push(event);
            }
        }
        shown.into_iter().map(warning_line).collect()
    }

    pub fn groups(&self) -> Vec<Group> {
        let mut groups: Vec<Group> = Vec::new();
        for process in &self.processes {
            let (name, bytes) = (self.group_name(process), memory(process).unwrap_or(0));
            match groups.iter_mut().find(|group| group.name == name) {
                Some(group) => (group.count, group.bytes) = (group.count + 1, group.bytes.saturating_add(bytes)),
                None => groups.push(Group { name: name.to_owned(), count: 1, bytes }),
            }
        }
        groups.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.name.cmp(&b.name)));
        groups
    }

    pub fn top_by_memory(&self, limit: usize) -> Vec<&ProcessView> {
        self.top(limit, |process| memory(process).filter(|_| self.owner.as_ref().is_none_or(|owner| owner == self.group_name(process))))
    }

    pub fn top_by_cpu(&self, limit: usize) -> Vec<&ProcessView> {
        self.top(limit, |process| process.cpu_percent.filter(|percent| *percent > 0).map(u64::from))
    }

    fn top(&self, limit: usize, value: impl Fn(&ProcessView) -> Option<u64>) -> Vec<&ProcessView> {
        let mut ranked: Vec<_> = self.processes.iter().filter_map(|process| Some((value(process)?, process))).collect();
        ranked.sort_by_key(|(value, process)| (std::cmp::Reverse(*value), process.key.pid));
        ranked.into_iter().take(limit).map(|(_, process)| process).collect()
    }

    fn group_name<'a>(&self, process: &'a ProcessView) -> &'a str {
        let label = process.owner.as_ref().and_then(|owner| match self.grouping {
            Grouping::Agent => owner.agent.as_deref().or(owner.run_id.as_deref()),
            Grouping::Repo => owner.repo.as_deref().or(owner.worktree.as_deref()),
        });
        label.unwrap_or("unowned")
    }
}

pub fn memory(process: &ProcessView) -> Option<u64> {
    process.footprint_bytes.or(process.resident_bytes)
}

fn labels(owner: Option<&Owner>, branch: bool) -> Vec<&str> {
    let Some(owner) = owner else { return Vec::new() };
    [owner.agent.as_deref(), owner.repo.as_deref(), owner.branch.as_deref().filter(|_| branch), owner.lane.as_deref().or(owner.run_id.as_deref())].into_iter().flatten().collect()
}

/// The owner labels and how the collector established them.
pub fn ownership(process: &ProcessView) -> String {
    let labels = labels(process.owner.as_ref(), true);
    let source = match process.attribution {
        Attribution::RegisteredRoot => "registered",
        Attribution::VerifiedDescendant => "verified descendant",
        Attribution::Unknown => "unverified",
    };
    if labels.is_empty() { "No known owner".to_owned() } else { format!("{} ({source})", labels.join(" · ")) }
}

fn warning_line(warning: &WarningView) -> WarningLine {
    let active = warning.status == WarningStatus::Active;
    let title = match &warning.subject {
        Some(subject) => format!("{} ({})", subject.name, subject.key.pid),
        None if warning.rule == RuleKind::HostPressureCritical => "Memory pressure critical".to_owned(),
        None => warning.rule.as_str().replace('_', " "),
    };
    let mut facts = Vec::new();
    if !active {
        facts.push(warning.status.as_str().to_owned());
    } else if warning.stale {
        facts.push(format!("not observed for {}", format::age(warning.stale_for_ms)));
    }
    if warning.rule == RuleKind::ActiveAfterCompletion {
        facts.push("CPU active after run ended".to_owned());
    }
    if active && matches!(warning.rule, RuleKind::ProcessMemoryGrowth | RuleKind::ActiveAfterCompletion) {
        facts.extend(warning.evidence.observed.map(|observed| format!("using {}", format::bytes(observed))));
    }
    facts.extend(labels(warning.owner.as_ref(), false).into_iter().map(str::to_owned));
    let rate = warning.evidence.rate_bytes_per_min.filter(|_| active);
    WarningLine { title, value: rate.map(|rate| format!("+{}/min", format::bytes(rate))).unwrap_or_default(), detail: facts.join(" · "), severity: active.then_some(warning.severity) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Fixture;

    fn fixture() -> Fixture {
        Fixture::read(concat!(env!("CARGO_MANIFEST_DIR"), "/fixtures/fixture.json").as_ref()).unwrap()
    }

    fn poll(fixture: &Fixture, asked_ms: u64) -> Result<Poll, String> {
        Ok(Poll { asked_ms, status: fixture.status.clone(), processes: fixture.processes.clone(), host: fixture.hosts.first().cloned() })
    }

    fn model(fixture: &Fixture) -> Model {
        let mut model = Model::default();
        model.apply(poll(fixture, 0), 0);
        model
    }

    fn pids(processes: Vec<&ProcessView>) -> Vec<u32> {
        processes.into_iter().map(|process| process.key.pid).collect()
    }

    #[test]
    fn a_collector_without_host_readings_still_delivers_warnings() {
        let fixture = fixture();
        let mut model = Model::default();
        model.apply(Ok(Poll { asked_ms: 0, status: fixture.status, processes: Vec::new(), host: None }), 0);
        assert!(model.host.memory.is_none() && !model.blind());
        assert_eq!(model.alert(), Some(Severity::Warning));
    }

    #[test]
    fn warnings_show_active_then_closed_episodes_once() {
        let lines = model(&fixture()).warnings();
        let shown: Vec<_> = lines.iter().map(|line| (line.title.as_str(), line.value.as_str(), line.detail.as_str(), line.severity)).collect();
        assert_eq!(shown, [("linker (4242)", "+768 MB/min", "using 1.5 GB · codex · stats · demo-lane", Some(Severity::Warning)), ("node (3131)", "", "ended · claude · usr", None)]);
    }

    #[test]
    fn a_completed_run_warning_names_the_condition_without_a_growth_rate() {
        let mut warning = fixture().status.active_warnings.remove(0);
        warning.rule = RuleKind::ActiveAfterCompletion;
        warning.evidence.rate_bytes_per_min = None;
        let line = warning_line(&warning);
        assert_eq!(line.title, "linker (4242)");
        assert_eq!(line.detail, "CPU active after run ended · using 1.5 GB · codex · stats · demo-lane");
        assert!(line.value.is_empty());
    }

    #[test]
    fn reopening_within_a_poll_interval_can_reuse_a_live_process_list() {
        let fixture = fixture();
        let mut model = model(&fixture);
        assert!(model.has_recent_processes(0));
        assert!(!model.has_recent_processes(crate::host::SAMPLE_MS));
        model.apply(Ok(Poll { asked_ms: 0, status: fixture.status, processes: Vec::new(), host: None }), 0);
        assert!(!model.has_recent_processes(0));
    }

    #[test]
    fn critical_warnings_come_first() {
        let mut fixture = fixture();
        let mut critical = fixture.status.active_warnings[0].clone();
        (critical.id, critical.rule, critical.severity, critical.sequence, critical.subject) = ("p1".to_owned(), RuleKind::HostPressureCritical, Severity::Critical, 1, None);
        fixture.status.active_warnings.push(critical);
        let model = model(&fixture);
        assert_eq!(model.alert(), Some(Severity::Critical));
        assert_eq!(model.warnings()[0].title, "Memory pressure critical");
    }

    #[test]
    fn stale_samples_are_never_shown_as_healthy() {
        let mut fixture = fixture();
        fixture.status.active_warnings.clear();
        fixture.status.stale = true;
        fixture.status.coverage.process_age_ms = 12_000;
        let stale = model(&fixture);
        assert!(stale.blind() && stale.pressure_index().is_none() && stale.top_by_memory(8).is_empty());
        assert_eq!(stale.connection_text(0), "Stale, last sample 12 s ago");
        fixture.status.coverage.process_age_ms = u64::MAX;
        assert_eq!(model(&fixture).connection_text(0), "Stale, last sample unknown");
    }

    #[test]
    fn a_reply_ages_while_the_next_one_is_awaited() {
        let fixture = fixture();
        let mut model = model(&fixture);
        model.expire(8_000);
        assert_eq!(model.connection_text(8_000), "Live, 9 s old");
        assert!(!model.blind());
        model.expire(9_000);
        assert_eq!(model.connection_text(9_000), "Stale, last sample 10 s ago");
        assert!(model.blind() && model.host.memory.is_none() && model.groups().is_empty());
        assert_eq!(model.alert(), Some(Severity::Warning), "an open episode stays visible");
        model.apply(poll(&fixture, 10_000), 22_000);
        model.expire(22_000);
        assert_eq!(model.connection_text(22_000), "Stale, last sample 13 s ago", "the round took 12 s");
    }

    #[test]
    fn a_disconnection_keeps_the_last_warnings_as_history() {
        let fixture = fixture();
        let mut model = model(&fixture);
        assert_eq!((model.blind(), model.pressure_index()), (false, Some(1)));
        model.apply(Err("socket missing".to_owned()), 100_000);
        model.apply(Err("connection refused".to_owned()), 102_000);
        assert_eq!((model.connection_text(165_000).as_str(), model.disconnection_reason()), ("Disconnected for 1 min", Some("connection refused")));
        assert!(model.blind() && model.alert().is_none() && model.pressure_index().is_none() && model.host.memory.is_none() && model.groups().is_empty());
        assert_eq!(model.warnings().len(), 2);
        model.apply(poll(&fixture, 170_000), 170_000);
        assert!(!model.blind() && model.disconnection_reason().is_none());
    }

    #[test]
    fn pausing_drops_every_current_value() {
        let mut model = model(&fixture());
        model.set_paused(true);
        assert_eq!(model.connection_text(0), "Paused");
        assert!(model.blind() && model.alert().is_none() && model.host.memory.is_none() && model.warnings().is_empty());
    }

    #[test]
    fn groups_cover_every_process_once_and_filter_the_memory_list() {
        let mut fixture = fixture();
        let mut model = model(&fixture);
        let group = |name: &str, count, bytes| Group { name: name.to_owned(), count, bytes };
        assert_eq!(model.groups(), [group("codex", 2, 2_415_919_104), group("unowned", 1, 104_857_600)]);
        assert_eq!(pids(model.top_by_memory(8)), [4242, 4250, 900]);
        model.owner = Some("unowned".to_owned());
        assert_eq!(pids(model.top_by_memory(8)), [900]);
        fixture.processes.pop();
        model.apply(poll(&fixture, 0), 0);
        assert_eq!(model.owner, None, "an owner without processes cannot stay selected");
        model.toggle_grouping();
        assert_eq!(model.groups()[0].name, "stats");
    }

    #[test]
    fn the_cpu_list_omits_unmeasured_processes() {
        assert_eq!(pids(model(&fixture()).top_by_cpu(8)), [4250, 4242]);
    }

    #[test]
    fn ownership_names_its_source() {
        let fixture = fixture();
        assert_eq!(ownership(&fixture.processes[0]), "codex · stats · feat/demo · demo-lane (verified descendant)");
        assert_eq!(ownership(&fixture.processes[2]), "No known owner");
    }
}
