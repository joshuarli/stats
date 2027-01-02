//! Summarizes a recording bundle per marked segment.

use crate::model::{Cpu, Disk, Psi, PsiGroup, Sample};
use crate::recording::{Bundle, BundleError, Entry, Group, Process, Reading, Stalled};
use deser::Serialize;
use std::collections::HashMap;
use std::fmt::Write;
use std::path::Path;

const UNMARKED: &str = "(before the first mark)";
const SECTOR_BYTES: u64 = 512;
const TEXT_ROWS: usize = 6;

#[derive(Debug, Serialize)]
pub struct Report {
    pub hostname: String,
    pub cpu_threads: u32,
    pub interval_ms: u64,
    pub damaged_lines: u64,
    pub segments: Vec<Segment>,
}

/// Activity from the last sample before a mark to the last sample before the next one.
#[derive(Debug, Default, Serialize)]
pub struct Segment {
    pub label: String,
    pub samples: u64,
    pub seconds: f64,
    pub longest_gap_seconds: f64,
    pub cpu_seconds: f64,
    pub cpu_iowait_seconds: f64,
    pub cpu_steal_seconds: f64,
    pub stalled_seconds: StalledSeconds,
    pub memory_used_peak_bytes: u64,
    pub swap_used_peak_bytes: u64,
    pub disk_read_bytes: u64,
    pub disk_write_bytes: u64,
    pub disk_writes: u64,
    pub groups: Vec<GroupUse>,
    pub processes: Vec<ProcessUse>,
}

/// Each is absent when the host does not report that pressure, as on macOS.
#[derive(Debug, Default, Clone, Copy, Serialize)]
pub struct StalledSeconds {
    pub cpu: Option<f64>,
    pub memory: Option<f64>,
    pub io: Option<f64>,
}

#[derive(Debug, Default, Serialize)]
pub struct GroupUse {
    pub path: String,
    pub name: String,
    pub cpu_seconds: f64,
    /// Absent when the host does not enable the memory controller for the cgroup.
    pub memory_peak_bytes: Option<u64>,
    /// Absent when the host does not enable the io controller for the cgroup, as is `write_bytes`.
    pub read_bytes: Option<u64>,
    pub write_bytes: Option<u64>,
    pub stalled_seconds: StalledSeconds,
}

#[derive(Debug, Default, Serialize)]
pub struct ProcessUse {
    pub pid: u32,
    pub start: u64,
    pub name: String,
    pub cpu_seconds: f64,
    pub rss_peak_bytes: u64,
}

/// A counter that went backwards was reset, so its whole new value is new activity.
fn grown(before: u64, after: u64) -> u64 {
    after.checked_sub(before).unwrap_or(after)
}

fn seconds(micros: u64) -> f64 {
    micros as f64 / 1e6
}

/// Without `before`, the counters started at zero inside this segment.
fn add_stalled(total: &mut StalledSeconds, before: Option<Stalled>, after: Stalled) {
    let add = |total: &mut Option<f64>, pick: fn(Stalled) -> Option<u64>| {
        let Some(after) = pick(after) else { return };
        let moved = before.map_or(Some(0), pick).map_or(0, |before| grown(before, after));
        *total.get_or_insert(0.0) += seconds(moved);
    };
    add(&mut total.cpu, |stalled| stalled.cpu_us);
    add(&mut total.memory, |stalled| stalled.memory_us);
    add(&mut total.io, |stalled| stalled.io_us);
}

fn host_stalled(sample: &Sample) -> Stalled {
    let total = |pick: fn(&Psi) -> Option<PsiGroup>| sample.psi.as_ref().and_then(pick).map(|group| group.total);
    Stalled { cpu_us: total(|psi| psi.cpu), memory_us: total(|psi| psi.memory), io_us: total(|psi| psi.io) }
}

fn physical(disk: &&Disk) -> bool {
    !disk.name.starts_with("dm-") && !disk.name.starts_with("md")
}

struct Segments {
    threads: u32,
    done: Vec<Segment>,
    current: Segment,
    host: Option<Sample>,
    groups: HashMap<String, Group>,
    processes: HashMap<(u32, u64), u64>,
}

impl Segments {
    fn mark(&mut self, label: String) {
        let finished = std::mem::replace(&mut self.current, Segment { label, ..Segment::default() });
        if finished.samples > 0 || finished.label != UNMARKED {
            self.done.push(finished);
        }
    }

    fn add(&mut self, reading: Reading) {
        let first = self.host.is_none();
        self.current.samples += 1;
        self.add_host(&reading.host);
        self.host = Some(reading.host);
        for group in &reading.groups {
            self.add_group(group, first);
        }
        self.groups = reading.groups.into_iter().map(|group| (group.path.clone(), group)).collect();
        for process in reading.processes {
            self.add_process(process, first);
        }
    }

    fn add_host(&mut self, after: &Sample) {
        let segment = &mut self.current;
        if let Some(mem) = &after.mem {
            segment.memory_used_peak_bytes = segment.memory_used_peak_bytes.max(mem.total.saturating_sub(mem.available));
            segment.swap_used_peak_bytes = segment.swap_used_peak_bytes.max(mem.swap_total.saturating_sub(mem.swap_free));
        }
        let Some(before) = &self.host else { return };
        let elapsed = after.mono_ms.saturating_sub(before.mono_ms) as f64 / 1000.0;
        segment.seconds += elapsed;
        segment.longest_gap_seconds = segment.longest_gap_seconds.max(elapsed);
        if let (Some(before), Some(after)) = (&before.cpu, &after.cpu) {
            let capacity = elapsed * f64::from(self.threads);
            let total = grown(before.total, after.total) as f64;
            let share = |pick: fn(&Cpu) -> u64| if total > 0.0 { grown(pick(before), pick(after)) as f64 / total * capacity } else { 0.0 };
            let iowait = share(|cpu| cpu.iowait.unwrap_or(0));
            let steal = share(|cpu| cpu.steal.unwrap_or(0));
            segment.cpu_iowait_seconds += iowait;
            segment.cpu_steal_seconds += steal;
            segment.cpu_seconds += share(|cpu| cpu.user) + share(|cpu| cpu.system);
        }
        add_stalled(&mut segment.stalled_seconds, Some(host_stalled(before)), host_stalled(after));
        for disk in after.disks.iter().flatten().filter(physical) {
            let Some(before) = before.disks.iter().flatten().find(|other| other.id == disk.id) else { continue };
            segment.disk_read_bytes += grown(before.read_sectors, disk.read_sectors) * SECTOR_BYTES;
            segment.disk_write_bytes += grown(before.write_sectors, disk.write_sectors) * SECTOR_BYTES;
            segment.disk_writes += grown(before.writes, disk.writes);
        }
    }

    fn add_group(&mut self, group: &Group, first: bool) {
        let index = self.current.groups.iter().position(|known| known.path == group.path).unwrap_or_else(|| {
            self.current.groups.push(GroupUse { path: group.path.clone(), name: group.path.clone(), ..GroupUse::default() });
            self.current.groups.len() - 1
        });
        let total = &mut self.current.groups[index];
        if let Some(memory) = &group.usage.memory {
            total.memory_peak_bytes = total.memory_peak_bytes.max(Some(memory.current));
        }
        if first {
            return;
        }
        let before = self.groups.get(&group.path);
        total.cpu_seconds += seconds(grown(before.map_or(0, |before| before.usage.cpu_usec), group.usage.cpu_usec));
        if let Some(io) = &group.usage.io {
            let earlier = before.and_then(|before| before.usage.io.as_ref());
            *total.read_bytes.get_or_insert(0) += grown(earlier.map_or(0, |io| io.read_bytes), io.read_bytes);
            *total.write_bytes.get_or_insert(0) += grown(earlier.map_or(0, |io| io.write_bytes), io.write_bytes);
        }
        add_stalled(&mut total.stalled_seconds, before.map(|before| before.stalled), group.stalled);
    }

    fn add_process(&mut self, process: Process, first: bool) {
        let before = self.processes.insert((process.pid, process.start), process.cpu_ms);
        if first {
            return;
        }
        let index = self.current.processes.iter().position(|known| (known.pid, known.start) == (process.pid, process.start)).unwrap_or_else(|| {
            self.current.processes.push(ProcessUse { pid: process.pid, start: process.start, ..ProcessUse::default() });
            self.current.processes.len() - 1
        });
        let total = &mut self.current.processes[index];
        total.name = process.name;
        total.cpu_seconds += grown(before.unwrap_or(0), process.cpu_ms) as f64 / 1000.0;
        total.rss_peak_bytes = total.rss_peak_bytes.max(process.rss_bytes);
    }
}

pub fn summarize(path: &Path) -> Result<Report, BundleError> {
    let mut bundle = Bundle::open(path)?;
    let threads = bundle.start.system.cpu.threads;
    let mut names = HashMap::new();
    let mut segments = Segments {
        threads,
        done: Vec::new(),
        current: Segment { label: UNMARKED.to_owned(), ..Segment::default() },
        host: None,
        groups: HashMap::new(),
        processes: HashMap::new(),
    };
    while let Some(entry) = bundle.next_entry()? {
        match entry {
            Entry::Sample(reading) => segments.add(*reading),
            Entry::Mark(mark) => segments.mark(mark.label),
            Entry::Container(container) => {
                names.insert(container.path, container.name);
            }
            Entry::Start(_) => {}
        }
    }
    segments.mark(String::new());
    let mut segments = segments.done;
    for segment in &mut segments {
        for group in &mut segment.groups {
            if let Some(name) = names.get(&group.path) {
                group.name.clone_from(name);
            }
        }
        segment.groups.sort_by(|left, right| right.cpu_seconds.total_cmp(&left.cpu_seconds));
        segment.processes.sort_by(|left, right| right.cpu_seconds.total_cmp(&left.cpu_seconds));
    }
    Ok(Report { hostname: bundle.start.system.hostname.clone(), cpu_threads: threads, interval_ms: bundle.start.interval_ms, damaged_lines: bundle.damaged_lines, segments })
}

fn printable(text: &str, width: usize) -> String {
    text.chars().map(|character| if character.is_control() { '?' } else { character }).take(width).collect()
}

fn mib(bytes: u64) -> u64 {
    bytes >> 20
}

fn mib_if_known(bytes: Option<u64>) -> String {
    bytes.map_or_else(|| "-".to_owned(), |bytes| mib(bytes).to_string())
}

fn stall_percent(stalled: Option<f64>, elapsed: f64) -> String {
    stalled.map_or_else(|| "-".to_owned(), |stalled| format!("{:.1}", if elapsed > 0.0 { stalled / elapsed * 100.0 } else { 0.0 }))
}

pub fn text(report: &Report) -> String {
    let mut out = String::new();
    let _ = writeln!(out, "{}: {} CPU threads, sampled every {} ms", printable(&report.hostname, 64), report.cpu_threads, report.interval_ms);
    if report.damaged_lines > 0 {
        let _ = writeln!(out, "{} unreadable lines were skipped", report.damaged_lines);
    }
    let _ = writeln!(out, "\ncores = CPU seconds / elapsed seconds; stall % = share of time some task waited for that resource; - = not measured\n");
    let _ = writeln!(out, "{:<28} {:>8} {:>6} {:>7} {:>7} {:>7} {:>9} {:>8} {:>9} {:>9} {:>8}", "segment", "seconds", "cores", "cpu st%", "mem st%", "io st%", "mem MiB", "swap MiB", "read MiB", "write MiB", "max gap");
    for segment in &report.segments {
        let per_second = |value: f64| if segment.seconds > 0.0 { value / segment.seconds } else { 0.0 };
        let _ = writeln!(
            out,
            "{:<28} {:>8.1} {:>6.2} {:>7} {:>7} {:>7} {:>9} {:>8} {:>9} {:>9} {:>7.1}s",
            printable(&segment.label, 28), segment.seconds, per_second(segment.cpu_seconds),
            stall_percent(segment.stalled_seconds.cpu, segment.seconds), stall_percent(segment.stalled_seconds.memory, segment.seconds), stall_percent(segment.stalled_seconds.io, segment.seconds),
            mib(segment.memory_used_peak_bytes), mib(segment.swap_used_peak_bytes), mib(segment.disk_read_bytes), mib(segment.disk_write_bytes), segment.longest_gap_seconds,
        );
    }
    for segment in report.segments.iter().filter(|segment| !(segment.groups.is_empty() && segment.processes.is_empty())) {
        let per_second = |value: f64| if segment.seconds > 0.0 { value / segment.seconds } else { 0.0 };
        let _ = writeln!(out, "\n{}", printable(&segment.label, 64));
        if !segment.groups.is_empty() {
            let _ = writeln!(out, "  {:<32} {:>6} {:>8} {:>9} {:>9} {:>9} {:>7} {:>7}", "cgroup", "cores", "cpu s", "peak MiB", "read MiB", "write MiB", "cpu st%", "io st%");
        }
        for group in segment.groups.iter().take(TEXT_ROWS) {
            let _ = writeln!(
                out,
                "  {:<32} {:>6.2} {:>8.1} {:>9} {:>9} {:>9} {:>7} {:>7}",
                printable(&group.name, 32), per_second(group.cpu_seconds), group.cpu_seconds, mib_if_known(group.memory_peak_bytes), mib_if_known(group.read_bytes), mib_if_known(group.write_bytes),
                stall_percent(group.stalled_seconds.cpu, segment.seconds), stall_percent(group.stalled_seconds.io, segment.seconds),
            );
        }
        if !segment.processes.is_empty() {
            let _ = writeln!(out, "  {:<32} {:>6} {:>8} {:>9}", "process", "cores", "cpu s", "peak MiB");
        }
        for process in segment.processes.iter().take(TEXT_ROWS) {
            let name = format!("{} [{}]", printable(&process.name, 20), process.pid);
            let _ = writeln!(out, "  {:<32} {:>6.2} {:>8.1} {:>9}", name, per_second(process.cpu_seconds), process.cpu_seconds, mib(process.rss_peak_bytes));
        }
        let hidden = segment.groups.len().saturating_sub(TEXT_ROWS) + segment.processes.len().saturating_sub(TEXT_ROWS);
        if hidden > 0 {
            let _ = writeln!(out, "  {hidden} more rows in --report-json");
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::{CpuInfo, Mem, ServiceMemory, ServiceUsage, SystemInfo};
    use crate::recording::{mark, Container, Start, Writer, FORMAT};
    use crate::test_support::scratch;

    fn reading(second: u64, busy: u64, idle: u64, groups: &[(&str, u64, u64)], processes: &[(u32, u64)]) -> Entry {
        let mut host = Sample::empty(second, second * 1000, second * 1000);
        host.cpu = Some(Cpu { user: busy, system: 0, idle, iowait: None, steal: None, total: busy + idle });
        host.mem = Some(Mem { total: 100 << 20, available: (90 - second) << 20, swap_total: 0, swap_free: 0, swap_activity: None, pressure: None });
        Entry::Sample(Box::new(Reading {
            host,
            groups: groups
                .iter()
                .map(|(path, cpu_usec, stalled)| Group {
                    path: (*path).to_owned(),
                    usage: ServiceUsage { cpu_usec: *cpu_usec, memory: Some(ServiceMemory { current: 5 << 20, peak: None }), io: None },
                    stalled: Stalled { cpu_us: Some(*stalled), memory_us: None, io_us: None },
                })
                .collect(),
            processes: processes.iter().map(|(pid, cpu_ms)| Process { pid: *pid, start: 1, name: "worker".to_owned(), cpu_ms: *cpu_ms, rss_bytes: 1 << 20 }).collect(),
        }))
    }

    #[test]
    fn activity_belongs_to_the_segment_it_happened_in() {
        let root = scratch("report");
        let path = root.join("run.jsonl");
        let system = SystemInfo { agent: "0".into(), hostname: "h".into(), os: None, kernel: "k".into(), arch: "a".into(), cpu: CpuInfo { model: None, threads: 4, cores: None, sockets: None, max_mhz: None } };
        let mut writer = Writer::create(&path, Start { format: FORMAT, at_ms: 0, interval_ms: 1000, system }).unwrap();
        writer.append(&Entry::Container(Container { path: "docker/a".into(), name: "db".into() })).unwrap();
        writer.append(&reading(1, 1000, 1000, &[("docker/a", 9_000_000, 500_000)], &[(7, 60_000)])).unwrap();
        mark(&path, 1000, "one").unwrap();
        writer.append(&reading(3, 1400, 1400, &[("docker/a", 11_000_000, 1_500_000)], &[(7, 61_000), (8, 500)])).unwrap();
        mark(&path, 3000, "two").unwrap();
        writer.append(&reading(4, 1800, 1400, &[("docker/a", 1_000_000, 0), ("docker/b", 3_000_000, 0)], &[(8, 1_500)])).unwrap();

        let report = summarize(&path).unwrap();
        let labels: Vec<_> = report.segments.iter().map(|segment| segment.label.as_str()).collect();
        assert_eq!(labels, [UNMARKED, "one", "two"]);
        let [before, one, two] = &report.segments[..] else { panic!("three segments") };
        assert_eq!((before.seconds, before.cpu_seconds, before.processes.len()), (0.0, 0.0, 0));
        assert_eq!((one.seconds, one.cpu_seconds, one.memory_used_peak_bytes >> 20), (2.0, 4.0, 13));
        assert_eq!((one.groups[0].name.as_str(), one.groups[0].cpu_seconds, one.groups[0].stalled_seconds.cpu), ("db", 2.0, Some(1.0)));
        assert_eq!(one.processes.iter().map(|process| (process.pid, process.cpu_seconds)).collect::<Vec<_>>(), [(7, 1.0), (8, 0.5)]);
        assert_eq!((one.groups[0].memory_peak_bytes, one.groups[0].read_bytes), (Some(5 << 20), None));
        assert_eq!((two.seconds, two.cpu_seconds), (1.0, 4.0));
        assert_eq!(two.groups.iter().map(|group| (group.path.as_str(), group.cpu_seconds)).collect::<Vec<_>>(), [("docker/b", 3.0), ("docker/a", 1.0)]);
        assert_eq!(two.processes.iter().map(|process| (process.pid, process.cpu_seconds)).collect::<Vec<_>>(), [(8, 1.0)]);
    }

    #[test]
    fn unmeasured_pressure_is_absent_and_a_missed_reading_adds_nothing() {
        let measured = |cpu_us| Stalled { cpu_us, memory_us: None, io_us: None };
        let mut total = StalledSeconds::default();
        add_stalled(&mut total, Some(measured(None)), measured(None));
        assert_eq!(total.cpu, None);
        add_stalled(&mut total, Some(measured(None)), measured(Some(900_000_000)));
        assert_eq!(total.cpu, Some(0.0));
        add_stalled(&mut total, Some(measured(Some(900_000_000))), measured(Some(901_000_000)));
        add_stalled(&mut total, None, measured(Some(2_000_000)));
        assert_eq!((total.cpu, total.memory), (Some(3.0), None));
    }

    #[test]
    fn a_host_only_recording_prints_no_empty_tables_or_zero_pressure() {
        let segment = Segment { label: "build".into(), seconds: 2.0, ..Segment::default() };
        let text = text(&Report { hostname: "mac".into(), cpu_threads: 8, interval_ms: 100, damaged_lines: 0, segments: vec![segment] });
        let row: Vec<_> = text.lines().find(|line| line.starts_with("build")).unwrap().split_whitespace().collect();
        assert_eq!(row[3..6], ["-", "-", "-"]);
        assert!(!text.contains("cgroup") && !text.contains("process"), "{text}");
    }
}
