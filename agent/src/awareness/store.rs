use super::model::{Checkpoint, PROTOCOL_VERSION};
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

pub const CHECKPOINT_FILE_NAME: &str = "awareness-state-v1.json";
const MAX_CHECKPOINT_BYTES: usize = 2 * 1024 * 1024;
const MAX_CHECKPOINT_RECORDS: usize = 1_024;
const MAX_CHECKPOINT_LINKS: usize = 8_192;

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(1);

pub fn load(path: &Path, boot_id: Option<&str>) -> Option<Checkpoint> {
    let metadata = fs::symlink_metadata(path).ok()?;
    if !metadata.file_type().is_file() {
        return None;
    }
    let file = fs::File::open(path).ok()?;
    let mut bytes = Vec::new();
    file.take((MAX_CHECKPOINT_BYTES + 1) as u64).read_to_end(&mut bytes).ok()?;
    if bytes.len() > MAX_CHECKPOINT_BYTES {
        return None;
    }
    let checkpoint: Checkpoint = deser_json::from_str(std::str::from_utf8(&bytes).ok()?).ok()?;
    if checkpoint.version != PROTOCOL_VERSION {
        return None;
    }
    let same_boot = checkpoint.boot_id.as_deref().is_some() && checkpoint.boot_id.as_deref() == boot_id;
    if !same_boot {
        return None;
    }
    if checkpoint.active.len() > MAX_CHECKPOINT_RECORDS
        || checkpoint.journal.len() > MAX_CHECKPOINT_RECORDS
        || checkpoint.registrations.len() > MAX_CHECKPOINT_RECORDS
        || checkpoint.links.len() > MAX_CHECKPOINT_LINKS
    {
        return None;
    }
    Some(checkpoint)
}

/// Encodes within the size limit by dropping the oldest journal entries; active episodes and
/// registrations are never dropped.
fn encode(mut checkpoint: Checkpoint) -> std::io::Result<String> {
    checkpoint.links.truncate(MAX_CHECKPOINT_LINKS);
    loop {
        let mut text = deser_json::to_string(&checkpoint).map_err(std::io::Error::other)?;
        text.push('\n');
        if text.len() <= MAX_CHECKPOINT_BYTES {
            return Ok(text);
        }
        if checkpoint.journal.is_empty() {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "checkpoint exceeds size limit"));
        }
        checkpoint.journal.drain(..checkpoint.journal.len().div_ceil(2));
    }
}

pub fn save(path: &Path, checkpoint: Checkpoint) -> std::io::Result<()> {
    let text = encode(checkpoint)?;
    let Some(parent) = path.parent() else {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "checkpoint path has no parent"));
    };
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "checkpoint path has no name"));
    };
    let temp = parent.join(format!(".{name}.{}.{}.tmp", std::process::id(), TEMP_COUNTER.fetch_add(1, Ordering::SeqCst)));
    let result = (|| {
        let mut file = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temp)?;
        file.write_all(text.as_bytes())?;
        file.flush()?;
        fs::rename(&temp, path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}


#[cfg(test)]
mod tests {
    use super::*;
    use crate::awareness::model::{Evidence, JournalEntry, Metric, PressureLevel, RuleKind, Severity, Transition, Trend, Unit, WarningStatus, WarningView};
    use std::os::unix::fs::MetadataExt;

    fn warning(sequence: u64) -> WarningView {
        WarningView {
            id: "host_pressure_critical-test".to_owned(),
            rule: RuleKind::HostPressureCritical,
            severity: Severity::Critical,
            status: WarningStatus::Active,
            transition: Transition::Opening,
            sequence,
            opened_mono_ms: 1,
            opened_wall_ms: 2,
            updated_mono_ms: 3,
            updated_wall_ms: 4,
            duration_ms: 0,
            confidence: crate::awareness::model::Confidence::Host,
            stale: false,
            stale_for_ms: 0,
            subject: None,
            owner: None,
            evidence: Evidence { metric: Metric::MemoryPressure, observed: Some(4), baseline: None, rate_bytes_per_min: None, threshold: 4, unit: Unit::KernelLevel, sample_age_ms: 0, trend: Trend::Critical },
        }
    }

    fn checkpoint() -> Checkpoint {
        Checkpoint {
            version: PROTOCOL_VERSION,
            boot_id: Some("boot".to_owned()),
            next_sequence: 2,
            episode_counter: 1,
            active: vec![warning(1)],
            journal: vec![JournalEntry { warning: warning(1), recipients: Vec::new() }],
            registrations: Vec::new(),
            links: Vec::new(),
        }
    }

    fn tmp(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!("stats-store-{}-{name}", std::process::id()))
    }

    #[test]
    fn checkpoint_round_trips_only_on_the_same_boot_and_with_private_file_mode() {
        let dir = tmp("roundtrip");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(CHECKPOINT_FILE_NAME);
        save(&path, checkpoint()).unwrap();
        let metadata = std::fs::metadata(&path).unwrap();
        assert_eq!(metadata.mode() & 0o777, 0o600);
        assert_eq!(load(&path, Some("boot")), Some(checkpoint()));
        assert_eq!(load(&path, Some("other-boot")), None);
        assert_eq!(load(&path, None), None);
        assert_eq!(load(&dir.join("missing"), Some("boot")), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn oversized_and_non_regular_checkpoints_are_ignored() {
        let dir = tmp("bounds");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(CHECKPOINT_FILE_NAME);
        std::fs::write(&path, vec![b' '; MAX_CHECKPOINT_BYTES + 1]).unwrap();
        assert_eq!(load(&path, Some("boot")), None);
        std::fs::remove_file(&path).unwrap();
        let target = dir.join("target.json");
        save(&target, checkpoint()).unwrap();
        std::os::unix::fs::symlink(&target, &path).unwrap();
        assert_eq!(load(&path, Some("boot")), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn restored_state_keeps_active_episode_identity_through_growth_recovery_and_missing_evidence() {
        use crate::awareness::platform::PressureReading;
        use crate::awareness::tracker::{RuleSettings, Tracker};
        use crate::awareness::model::{ProcessKey, ProcessScan, ProcessSnapshot, Owner};
        let mut tracker = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), Some("host".to_owned()));
        let root = ProcessSnapshot { pid: 100, ppid: 1, pgid: 100, uid: 501, start: 10, name: "root".to_owned(), footprint_bytes: Some(500), resident_bytes: Some(500), peak_bytes: None, cpu_time_ns: Some(0), disk_read_bytes: None, disk_write_bytes: None };
        let child = |memory: u64| ProcessSnapshot { pid: 101, ppid: 100, pgid: 101, uid: 501, start: 20, name: "child".to_owned(), footprint_bytes: Some(memory), resident_bytes: Some(memory), peak_bytes: None, cpu_time_ns: Some(0), disk_read_bytes: None, disk_write_bytes: None };
        let scan = |now: u64, processes: Vec<ProcessSnapshot>| ProcessScan { mono_ms: now, wall_ms: 1_700_000_000_000 + now, listed: processes.len() as u32, denied: 0, elapsed_ms: 1, processes, complete: true };
        tracker.observe_processes(&scan(0, vec![root.clone(), child(1_000)]));
        tracker.register(ProcessKey { pid: 100, start: 10 }, Some(Owner { run_id: Some("run-1".to_owned()), agent: Some("worker".to_owned()), repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }), 0, 0).unwrap();
        let mut memory = 1_000;
        let mut opening = Vec::new();
        for tick in 1..=3 {
            memory += 100;
            opening.extend(tracker.observe_processes(&scan(tick * 1_000, vec![root.clone(), child(memory)])));
        }
        assert_eq!(opening.len(), 1);
        let active_id = opening[0].id.clone();
        let checkpoint = tracker.checkpoint();

        let mut restored = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), Some("host".to_owned()));
        restored.restore_checkpoint(checkpoint.clone());
        assert_eq!(restored.active_warnings(4_000).len(), 1);
        assert_eq!(restored.active_warnings(4_000)[0].id, active_id);
        assert!(restored.observe_processes(&scan(4_000, vec![root.clone(), child(memory)])).is_empty());
        assert_eq!(restored.explain(101, 4_000).unwrap().attribution, crate::awareness::model::Attribution::VerifiedDescendant);
        let events = restored.observe_processes(&scan(5_000, vec![root.clone(), child(memory)]));
        assert!(events.is_empty(), "restored active episode must not duplicate opening or recover early");
        let recovery = restored.observe_processes(&scan(6_000, vec![root.clone(), child(memory)]));
        assert_eq!(recovery.len(), 1);
        assert_eq!(recovery[0].id, active_id);
        assert_eq!(recovery[0].transition, Transition::Recovery);
        assert!(recovery[0].sequence > checkpoint.next_sequence.saturating_sub(1));

        let mut restored_again = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), Some("host".to_owned()));
        restored_again.restore_checkpoint(checkpoint.clone());
        let lost = restored_again.observe_processes(&scan(5_000, vec![root.clone()]));
        assert_eq!(lost.len(), 1);
        assert_eq!(lost[0].transition, Transition::Lost);
        assert_eq!(lost[0].id, active_id);
        assert!(restored_again.observe_processes(&scan(6_000, vec![root])).is_empty());

        let mut wrong_boot = Tracker::new(RuleSettings::test(), Some("other-boot".to_owned()), None);
        wrong_boot.restore_checkpoint(checkpoint);
        assert!(wrong_boot.active_warnings(4_000).is_empty());
        let mut pressure_tracker = Tracker::new(RuleSettings::test(), Some("boot".to_owned()), None);
        pressure_tracker.observe_pressure(PressureReading { mono_ms: 0, wall_ms: 1_700_000_000_000, level: PressureLevel::Critical, total_bytes: 1, available_bytes: Some(1), swap_in_bytes: None, swap_out_bytes: None });
        let pressure_checkpoint = pressure_tracker.checkpoint();
        assert_eq!(pressure_checkpoint.active.len(), 1);
    }

    #[test]
    fn a_full_journal_is_trimmed_to_fit_while_active_state_survives() {
        let dir = tmp("full");
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(CHECKPOINT_FILE_NAME);
        let mut full = checkpoint();
        full.journal = (1..=1_024)
            .map(|sequence| JournalEntry { warning: WarningView { id: "\u{1}".repeat(1_024), ..warning(sequence) }, recipients: Vec::new() })
            .collect();
        save(&path, full).unwrap();
        let loaded = load(&path, Some("boot")).unwrap();
        assert_eq!(loaded.active, checkpoint().active);
        assert!(!loaded.journal.is_empty() && loaded.journal.len() < 1_024);
        assert_eq!(loaded.journal.last().unwrap().warning.sequence, 1_024);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
