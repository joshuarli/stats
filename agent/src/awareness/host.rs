use super::platform::Source;
use deser::{Deserialize, Serialize};
use std::sync::{Mutex, MutexGuard};

const REUSE_MS: u64 = 1_000;

/// Host counters for a local viewer. Ticks and bytes are cumulative; an absent group was not readable.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostReading {
    pub mono_ms: u64,
    pub wall_ms: u64,
    pub age_ms: u64,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub uptime_ms: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub cpu: Option<CpuTicks>,
    /// One entry per logical core, in the kernel's order.
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub cores: Option<Vec<CpuTicks>>,
    /// How many of the last entries in `cores` belong to the fastest core type.
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub performance_cores: Option<u32>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub load_milli: Option<Vec<u64>>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub memory: Option<HostMemory>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub networks: Option<Vec<HostNetwork>>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub gpu: Option<GpuTicks>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CpuTicks {
    pub user: u64,
    pub system: u64,
    pub idle: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostMemory {
    pub total_bytes: u64,
    pub available_bytes: u64,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub app_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub wired_bytes: Option<u64>,
    #[deser(default, skip_serializing_if = Option::is_none)]
    pub compressed_bytes: Option<u64>,
    pub swap_total_bytes: u64,
    pub swap_used_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostNetwork {
    pub id: String,
    pub rx_bytes: u64,
    pub tx_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GpuTicks {
    pub active: u64,
    pub total: u64,
}

#[derive(Default)]
struct Cache {
    latest: Option<HostReading>,
    reading: bool,
}

/// Reads the host only when a viewer asks, and never lets one viewer wait on another's read.
#[derive(Default)]
pub struct HostCache(Mutex<Cache>);

impl HostCache {
    fn lock(&self) -> MutexGuard<'_, Cache> {
        self.0.lock().expect("host reading lock poisoned")
    }

    pub fn read(&self, source: &dyn Source) -> Result<HostReading, &'static str> {
        let now = source.monotonic_ms().ok_or("monotonic clock is unavailable")?;
        {
            let mut cache = self.lock();
            if let Some(mut latest) = cache.latest.clone() {
                latest.age_ms = now.saturating_sub(latest.mono_ms);
                if cache.reading || latest.age_ms < REUSE_MS {
                    return Ok(latest);
                }
            } else if cache.reading {
                return Err("the first host reading is still in progress; retry");
            }
            cache.reading = true;
        }
        let reading = source.read_host();
        let mut cache = self.lock();
        cache.reading = false;
        let reading = reading.ok_or("host counters are unavailable")?;
        cache.latest = Some(reading.clone());
        Ok(reading)
    }
}
