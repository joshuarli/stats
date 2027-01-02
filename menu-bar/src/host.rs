//! Turns cumulative collector readings into rates and chart history.

use std::collections::VecDeque;

use stats::awareness::host::{CpuTicks, GpuTicks, HostMemory, HostReading};

pub const SAMPLE_MS: u64 = 2_000;
pub const WINDOW_MS: u64 = 5 * 60 * 1_000;
pub const CAPACITY: usize = (WINDOW_MS / SAMPLE_MS) as usize;
const MAX_GAP_MS: u64 = 15_000;
/// A sample this old no longer describes the host. The collector uses the same limit.
pub const MAX_AGE_MS: u64 = 10_000;
const SMOOTHING: f64 = 0.3;

#[derive(Debug, Clone, PartialEq)]
pub struct CpuUsage {
    pub system: f64,
    pub user: f64,
    /// Empty unless every core has a rate, because a missing core would shift the others.
    pub cores: Vec<f64>,
    pub performance_cores: Option<usize>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct NetworkUsage {
    pub upload: f64,
    pub download: f64,
    pub total_up: u64,
    pub total_down: u64,
    pub busiest: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point {
    pub wall_ms: u64,
    pub value: f64,
}

#[derive(Debug, Clone, Copy)]
pub enum Series {
    System,
    User,
    App,
    Wired,
    Compressed,
    Free,
    Gpu,
    Upload,
    Download,
}

const SERIES: usize = Series::Download as usize + 1;

/// Smoothed samples covering the chart window.
#[derive(Default)]
struct History {
    points: VecDeque<Point>,
    smoothed: Option<f64>,
}

impl History {
    /// None marks a gap: the next sample is not smoothed with one from before it.
    fn push(&mut self, wall_ms: u64, value: Option<f64>) {
        self.smoothed = value.map(|value| self.smoothed.map_or(value, |old| SMOOTHING * value + (1.0 - SMOOTHING) * old));
        if let Some(value) = self.smoothed {
            while self.points.len() == CAPACITY || self.points.front().is_some_and(|point| wall_ms.saturating_sub(point.wall_ms) > WINDOW_MS) {
                self.points.pop_front();
            }
            self.points.push_back(Point { wall_ms, value });
        }
    }
}

/// A value the readings do not support is None, never zero.
#[derive(Default)]
pub struct HostMetrics {
    pub cpu: Option<CpuUsage>,
    pub memory: Option<HostMemory>,
    pub gpu: Option<f64>,
    pub network: Option<NetworkUsage>,
    history: [History; SERIES],
    previous: Option<HostReading>,
}

impl HostMetrics {
    pub fn history(&self, series: Series) -> &VecDeque<Point> {
        &self.history[series as usize].points
    }

    pub fn apply(&mut self, reading: Option<HostReading>, wall_ms: u64) {
        let Some(reading) = reading.filter(|reading| reading.age_ms < MAX_AGE_MS) else {
            return self.clear();
        };
        if self.previous.as_ref().is_some_and(|previous| previous.mono_ms == reading.mono_ms) {
            return;
        }
        let base = self.previous.take().filter(|base| reading.mono_ms > base.mono_ms && reading.mono_ms - base.mono_ms <= MAX_GAP_MS);
        let base = base.as_ref();
        self.cpu = base.and_then(|base| cpu_usage(base, &reading));
        self.memory = reading.memory.clone();
        self.gpu = base.and_then(|base| gpu_usage(base.gpu.as_ref()?, reading.gpu.as_ref()?));
        self.network = base.and_then(|base| network_usage(base, &reading));
        self.previous = Some(reading);
        self.record(wall_ms);
    }

    /// Drops the current values and keeps the history, whose charts then show a gap.
    pub fn clear(&mut self) {
        (self.cpu, self.memory, self.gpu, self.network, self.previous) = (None, None, None, None, None);
        self.record(0);
    }

    fn record(&mut self, wall_ms: u64) {
        let share = |bytes: fn(&HostMemory) -> Option<u64>| {
            let memory = self.memory.as_ref().filter(|memory| memory.total_bytes > 0)?;
            Some(bytes(memory)? as f64 / memory.total_bytes as f64)
        };
        let (cpu, network) = (self.cpu.as_ref(), self.network.as_ref());
        let mut values = [None; SERIES];
        values[Series::System as usize] = cpu.map(|cpu| cpu.system);
        values[Series::User as usize] = cpu.map(|cpu| cpu.user);
        let memory = [share(|memory| memory.app_bytes), share(|memory| memory.wired_bytes), share(|memory| memory.compressed_bytes), share(|memory| Some(memory.available_bytes))];
        // The stacked chart needs all four.
        if memory.iter().all(Option::is_some) {
            values[Series::App as usize..=Series::Free as usize].copy_from_slice(&memory);
        }
        values[Series::Gpu as usize] = self.gpu;
        values[Series::Upload as usize] = network.map(|network| network.upload);
        values[Series::Download as usize] = network.map(|network| network.download);
        for (history, value) in self.history.iter_mut().zip(values) {
            history.push(wall_ms, value);
        }
    }
}

fn delta(old: u64, new: u64) -> Option<f64> {
    new.checked_sub(old).map(|value| value as f64)
}

/// System and user shares of the time between two readings.
fn shares(old: &CpuTicks, new: &CpuTicks) -> Option<(f64, f64)> {
    let (system, user, idle) = (delta(old.system, new.system)?, delta(old.user, new.user)?, delta(old.idle, new.idle)?);
    let total = system + user + idle;
    (total > 0.0).then(|| (system / total, user / total))
}

fn cpu_usage(old: &HostReading, new: &HostReading) -> Option<CpuUsage> {
    let (system, user) = shares(old.cpu.as_ref()?, new.cpu.as_ref()?)?;
    let cores = old.cores.as_ref().zip(new.cores.as_ref()).filter(|(old, new)| old.len() == new.len());
    let cores = cores.and_then(|(old, new)| old.iter().zip(new).map(|(old, new)| shares(old, new).map(|(system, user)| system + user)).collect());
    Some(CpuUsage { system, user, cores: cores.unwrap_or_default(), performance_cores: new.performance_cores.map(|count| count as usize) })
}

fn gpu_usage(old: &GpuTicks, new: &GpuTicks) -> Option<f64> {
    let (active, total) = (delta(old.active, new.active)?, delta(old.total, new.total)?);
    (total > 0.0).then(|| (active / total).min(1.0))
}

fn network_usage(old: &HostReading, new: &HostReading) -> Option<NetworkUsage> {
    let (before, now) = (old.networks.as_ref()?, new.networks.as_ref().filter(|networks| !networks.is_empty())?);
    let seconds = (new.mono_ms - old.mono_ms) as f64 / 1_000.0;
    let mut usage = NetworkUsage { upload: 0.0, download: 0.0, total_up: 0, total_down: 0, busiest: None };
    let mut most = -1.0;
    for network in now {
        usage.total_up += network.tx_bytes;
        usage.total_down += network.rx_bytes;
        let Some(base) = before.iter().find(|base| base.id == network.id) else { continue };
        let (up, down) = (delta(base.tx_bytes, network.tx_bytes)?, delta(base.rx_bytes, network.rx_bytes)?);
        usage.upload += up / seconds;
        usage.download += down / seconds;
        if up + down > most {
            most = up + down;
            usage.busiest = Some(network.id.clone());
        }
    }
    Some(usage)
}

#[cfg(test)]
mod tests {
    use super::*;
    use stats::awareness::host::HostNetwork;

    fn network(id: &str, rx_bytes: u64, tx_bytes: u64) -> HostNetwork {
        HostNetwork { id: id.to_owned(), rx_bytes, tx_bytes }
    }

    /// Two readings two seconds apart with easily checked differences.
    fn pair() -> (HostReading, HostReading) {
        let ticks = |user, system, idle| CpuTicks { user, system, idle };
        let memory = HostMemory { total_bytes: 100, available_bytes: 40, app_bytes: Some(30), wired_bytes: Some(20), compressed_bytes: Some(10), swap_total_bytes: 0, swap_used_bytes: 0 };
        let old = HostReading {
            mono_ms: 1_000,
            cpu: Some(ticks(100, 100, 100)),
            cores: Some(vec![ticks(100, 100, 100); 2]),
            performance_cores: Some(1),
            memory: Some(memory),
            networks: Some(vec![network("en0", 1_000, 500), network("en1", 0, 0)]),
            gpu: Some(GpuTicks { active: 10, total: 100 }),
            ..HostReading::default()
        };
        let new = HostReading {
            mono_ms: 3_000,
            cpu: Some(ticks(130, 110, 160)),
            cores: Some(vec![ticks(150, 150, 100), ticks(100, 100, 200)]),
            networks: Some(vec![network("en0", 5_000, 2_500), network("en1", 10, 0)]),
            gpu: Some(GpuTicks { active: 60, total: 200 }),
            ..old.clone()
        };
        (old, new)
    }

    fn metrics(readings: &[&HostReading]) -> HostMetrics {
        let mut metrics = HostMetrics::default();
        for (index, reading) in readings.iter().enumerate() {
            metrics.apply(Some((*reading).clone()), index as u64 * SAMPLE_MS);
        }
        metrics
    }

    #[test]
    fn rates_need_two_readings() {
        let (old, new) = pair();
        let first = metrics(&[&old]);
        assert!(first.cpu.is_none() && first.gpu.is_none() && first.network.is_none());
        assert_eq!(first.memory, old.memory);
        let second = metrics(&[&old, &new]);
        assert_eq!(second.cpu, Some(CpuUsage { system: 0.1, user: 0.3, cores: vec![1.0, 0.0], performance_cores: Some(1) }));
        assert_eq!(second.gpu, Some(0.5));
        assert_eq!(second.network, Some(NetworkUsage { upload: 1_000.0, download: 2_005.0, total_up: 2_500, total_down: 5_010, busiest: Some("en0".to_owned()) }));
    }

    #[test]
    fn regressed_counters_are_unknown_not_zero() {
        let (old, mut new) = pair();
        new.cpu.as_mut().unwrap().user = 1;
        new.gpu.as_mut().unwrap().active = 0;
        new.networks.as_mut().unwrap()[0].rx_bytes = 0;
        let host = metrics(&[&old, &new]);
        assert!(host.cpu.is_none() && host.gpu.is_none() && host.network.is_none() && host.memory.is_some());
        assert!(host.history(Series::System).is_empty());
        let mut later = new.clone();
        later.mono_ms += SAMPLE_MS;
        later.gpu = Some(GpuTicks { active: 50, total: 300 });
        assert_eq!(metrics(&[&old, &new, &later]).gpu, Some(0.5), "the reading after a reset is a usable base");
    }

    #[test]
    fn one_bad_core_hides_only_the_core_columns() {
        let (old, mut new) = pair();
        new.cores.as_mut().unwrap()[1].idle = 0;
        let cpu = metrics(&[&old, &new]).cpu.unwrap();
        assert_eq!((cpu.user, cpu.cores.len()), (0.3, 0));
    }

    #[test]
    fn rates_are_not_averaged_over_a_gap() {
        let (mut old, mut new) = pair();
        new.mono_ms = old.mono_ms + MAX_GAP_MS + 1;
        assert!(metrics(&[&old, &new]).cpu.is_none());
        new.mono_ms = old.mono_ms - 1;
        assert!(metrics(&[&old, &new]).cpu.is_none(), "the collector's clock restarted");
        old.age_ms = MAX_AGE_MS;
        assert!(metrics(&[&old]).memory.is_none(), "an old reading is not current");
    }

    #[test]
    fn a_repeated_reading_keeps_the_current_rate() {
        let (old, new) = pair();
        let host = metrics(&[&old, &new, &new]);
        assert_eq!((host.gpu, host.history(Series::Gpu).len()), (Some(0.5), 1));
    }

    #[test]
    fn missing_groups_stay_missing_and_a_lost_reading_clears_all() {
        let (old, mut new) = pair();
        new.gpu = None;
        new.networks = Some(Vec::new());
        let mut host = metrics(&[&old, &new]);
        assert!(host.gpu.is_none() && host.network.is_none() && host.cpu.is_some());
        host.apply(None, 10);
        assert!(host.cpu.is_none() && host.memory.is_none());
        assert_eq!(host.history(Series::System).len(), 1);
        host.apply(Some(new), 20);
        assert!(host.memory.is_some(), "the same reading is current again");
    }

    #[test]
    fn history_is_bounded_and_keeps_the_newest() {
        let (mut reading, _) = pair();
        let mut host = HostMetrics::default();
        for index in 0..CAPACITY as u64 + 5 {
            reading.mono_ms += SAMPLE_MS;
            host.apply(Some(reading.clone()), index);
        }
        let points = host.history(Series::App);
        assert_eq!((points.len(), points[0].wall_ms), (CAPACITY, 5));
    }
}
