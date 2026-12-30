use crate::CollectionScope;
use crate::awareness::host::{CpuTicks, HostMemory, HostNetwork, HostReading};
use crate::families::Family;
use crate::model::{sequence_for, Cpu, Disk, FileSystem, Load, Mem, Net, Psi, Sample, SwapActivity, SystemInfo, Unavailable};
use crate::parse::{
    file_systems, fixed3, parse_cores, parse_cpu, parse_diskstats, clean_text, parse_cpuinfo, parse_meminfo, parse_mounts, parse_os_release, parse_psi, parse_vmstat_swap, statfs_facts,
};
use std::collections::HashSet;
use std::ffi::CString;
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

const CPU_LIMIT: usize = 262_144;
const MEMINFO_LIMIT: usize = 65_536;
const DISKSTATS_LIMIT: usize = 262_144;
const PRESSURE_LIMIT: usize = 16_384;
const MOUNTS_LIMIT: usize = 65_536;
const VMSTAT_LIMIT: usize = 65_536;
const COUNTER_LIMIT: usize = 64;

fn read_bounded(path: &Path, buffer: &mut Vec<u8>, limit: usize) -> std::io::Result<()> {
    buffer.clear();
    let file = File::open(path)?;
    file.take(limit as u64 + 1).read_to_end(buffer)?;
    if buffer.len() > limit {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "input exceeds limit"));
    }
    Ok(())
}

fn read_names(path: &str) -> std::io::Result<Vec<String>> {
    let mut names = Vec::new();
    for entry in fs::read_dir(path)? {
        if let Ok(name) = entry?.file_name().into_string() {
            names.push(name);
        }
    }
    Ok(names)
}

fn valid_disk_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 32
        && !name.starts_with("loop")
        && !name.starts_with("ram")
        && !name.starts_with("zram")
        && !name.starts_with("fd")
        && name.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-'))
}

fn valid_ifname(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 15
        && name != "lo"
        && name.bytes().all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b':' | b'@' | b'-'))
}

fn valid_uuid(value: &str) -> bool {
    value.len() == 36
        && value.char_indices().all(|(index, character)| match index {
            8 | 13 | 18 | 23 => character == '-',
            _ => character.is_ascii_hexdigit(),
        })
}

fn parse_counter(text: &[u8]) -> Option<u64> {
    let text = std::str::from_utf8(text).ok()?.trim();
    if text.is_empty() || text.len() > 20 || !text.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    if text.len() > 1 && text.starts_with('0') {
        return None;
    }
    text.parse::<u64>().ok()
}

fn read_counter(path: &str, buffer: &mut Vec<u8>) -> Option<u64> {
    read_bounded(Path::new(path), buffer, COUNTER_LIMIT).ok()?;
    parse_counter(buffer)
}

fn monotonic_ms() -> Option<u64> {
    let mut value: libc::timespec = unsafe { std::mem::zeroed() };
    if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut value) } != 0 || value.tv_sec < 0 {
        return None;
    }
    let seconds = u64::try_from(value.tv_sec).ok()?;
    let nanos = u64::try_from(value.tv_nsec).ok()?;
    seconds.checked_mul(1000)?.checked_add(nanos / 1_000_000)
}

fn wall_ms() -> Option<u64> {
    let elapsed = SystemTime::now().duration_since(UNIX_EPOCH).ok()?;
    u64::try_from(elapsed.as_millis()).ok()
}

fn boot_id() -> Option<String> {
    let mut buffer = Vec::with_capacity(64);
    read_bounded(Path::new("/proc/sys/kernel/random/boot_id"), &mut buffer, COUNTER_LIMIT).ok()?;
    let value = std::str::from_utf8(&buffer).ok()?.trim();
    valid_uuid(value).then(|| value.to_owned())
}

struct SystemFacts {
    load: Load,
    uptime_ms: u64,
    cpu_count: Option<u16>,
}

fn system_facts() -> Option<SystemFacts> {
    let mut info: libc::sysinfo = unsafe { std::mem::zeroed() };
    if unsafe { libc::sysinfo(&mut info) } != 0 {
        return None;
    }
    let uptime = u64::try_from(info.uptime).ok()?;
    let cpu = unsafe { libc::sysconf(libc::_SC_NPROCESSORS_ONLN) };
    let cpu_count = (1..=4096).contains(&cpu).then(|| u16::try_from(cpu).ok()).flatten();
    Some(SystemFacts {
        load: Load {
            one: fixed3(info.loads[0]),
            five: fixed3(info.loads[1]),
            fifteen: fixed3(info.loads[2]),
        },
        uptime_ms: uptime.checked_mul(1000)?,
        cpu_count,
    })
}

fn read_disks(buffer: &mut Vec<u8>) -> Option<Vec<Disk>> {
    let names = read_names("/sys/block").ok()?;
    let whole: HashSet<String> = names.into_iter().filter(|name| valid_disk_name(name)).collect();
    read_bounded(Path::new("/proc/diskstats"), buffer, DISKSTATS_LIMIT).ok()?;
    parse_diskstats(buffer, &whole)
}

fn physical_interface(name: &str) -> bool {
    Path::new("/sys/class/net").join(name).join("device").exists()
}

fn sampled_interfaces(names: Vec<String>, include_virtual: bool, physical: impl Fn(&str) -> bool) -> Vec<String> {
    let mut ranked: Vec<(bool, String)> = names
        .into_iter()
        .filter(|name| valid_ifname(name))
        .map(|name| (physical(&name), name))
        .filter(|(physical, _)| include_virtual || *physical)
        .collect();
    ranked.sort_by(|left, right| right.0.cmp(&left.0).then_with(|| left.1.cmp(&right.1)));
    ranked.into_iter().map(|(_, name)| name).collect()
}

fn read_nets(include_virtual: bool, buffer: &mut Vec<u8>) -> Option<Vec<Net>> {
    let names = sampled_interfaces(read_names("/sys/class/net").ok()?, include_virtual, physical_interface);
    let mut nets = Vec::new();
    for name in names {
        let mut path = format!("/sys/class/net/{name}/statistics/");
        let directory = path.len();
        let mut counter = |field: &str| {
            path.truncate(directory);
            path.push_str(field);
            read_counter(&path, buffer)
        };
        let Some(rx_bytes) = counter("rx_bytes") else { continue };
        let Some(rx_packets) = counter("rx_packets") else { continue };
        let Some(rx_drops) = counter("rx_dropped") else { continue };
        let Some(rx_errors) = counter("rx_errors") else { continue };
        let Some(tx_bytes) = counter("tx_bytes") else { continue };
        let Some(tx_packets) = counter("tx_packets") else { continue };
        let Some(tx_drops) = counter("tx_dropped") else { continue };
        let Some(tx_errors) = counter("tx_errors") else { continue };
        nets.push(Net {
            id: name,
            rx_bytes,
            rx_packets,
            rx_drops,
            rx_errors,
            tx_bytes,
            tx_packets,
            tx_drops: Some(tx_drops),
            tx_errors,
        });
        if nets.len() == 16 {
            break;
        }
    }
    Some(nets)
}

fn statfs(mount: &str) -> Option<(u64, u64)> {
    let path = CString::new(mount.as_bytes()).ok()?;
    let mut value: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statfs(path.as_ptr(), &mut value) } != 0 {
        return None;
    }
    let block_size = u64::try_from(value.f_bsize).ok()?;
    let total = u64::try_from(value.f_blocks).ok()?;
    let available = u64::try_from(value.f_bavail).ok()?;
    statfs_facts(total, block_size, available)
}

fn read_filesystems(buffer: &mut Vec<u8>, include_virtual: bool) -> Option<Vec<FileSystem>> {
    read_bounded(Path::new("/proc/self/mounts"), buffer, MOUNTS_LIMIT).ok()?;
    let mounts = parse_mounts(buffer, include_virtual);
    if mounts.is_empty() {
        return Some(Vec::new());
    }
    let filesystems = file_systems(mounts, statfs);
    if filesystems.is_empty() { None } else { Some(filesystems) }
}

fn read_psi(buffers: &mut [Vec<u8>; 3]) -> Option<Psi> {
    let [cpu, memory, io] = buffers;
    let cpu_ok = read_bounded(Path::new("/proc/pressure/cpu"), cpu, PRESSURE_LIMIT).is_ok();
    let memory_ok = read_bounded(Path::new("/proc/pressure/memory"), memory, PRESSURE_LIMIT).is_ok();
    let io_ok = read_bounded(Path::new("/proc/pressure/io"), io, PRESSURE_LIMIT).is_ok();
    if !cpu_ok && !memory_ok && !io_ok {
        return None;
    }
    parse_psi(if cpu_ok { cpu } else { b"" }, if memory_ok { memory } else { b"" }, if io_ok { io } else { b"" })
}

fn read_swap_activity(buffer: &mut Vec<u8>) -> Option<SwapActivity> {
    let page_size = u64::try_from(unsafe { libc::sysconf(libc::_SC_PAGESIZE) }).ok().filter(|size| *size > 0)?;
    read_bounded(Path::new("/proc/vmstat"), buffer, VMSTAT_LIMIT).ok()?;
    parse_vmstat_swap(buffer, page_size)
}

fn read_mem(buffer: &mut Vec<u8>) -> Option<Mem> {
    read_bounded(Path::new("/proc/meminfo"), buffer, MEMINFO_LIMIT).ok()?;
    let mut mem = parse_meminfo(buffer)?;
    mem.swap_activity = read_swap_activity(buffer);
    Some(mem)
}

fn cpu_ticks(cpu: &Cpu) -> CpuTicks {
    CpuTicks { user: cpu.user, system: cpu.system, idle: cpu.idle.saturating_add(cpu.iowait.unwrap_or(0)) }
}

pub(crate) fn host_reading(mono_ms: u64, wall_ms: u64) -> HostReading {
    let mut buffer = Vec::new();
    let read = read_bounded(Path::new("/proc/stat"), &mut buffer, CPU_LIMIT).is_ok();
    let cpu = read.then(|| parse_cpu(&buffer)).flatten();
    let cores = read.then(|| parse_cores(&buffer)).flatten();
    let facts = system_facts();
    let memory = read_bounded(Path::new("/proc/meminfo"), &mut buffer, MEMINFO_LIMIT).ok().and_then(|()| parse_meminfo(&buffer));
    HostReading {
        mono_ms,
        wall_ms,
        age_ms: 0,
        uptime_ms: facts.as_ref().map(|facts| facts.uptime_ms),
        cpu: cpu.as_ref().map(cpu_ticks),
        cores: cores.map(|cores| cores.iter().map(cpu_ticks).collect()),
        performance_cores: None,
        load_milli: facts.map(|facts| vec![facts.load.one.0, facts.load.five.0, facts.load.fifteen.0]),
        memory: memory.map(|memory| HostMemory {
            total_bytes: memory.total,
            available_bytes: memory.available,
            app_bytes: None,
            wired_bytes: None,
            compressed_bytes: None,
            swap_total_bytes: memory.swap_total,
            swap_used_bytes: memory.swap_total.saturating_sub(memory.swap_free),
        }),
        networks: read_nets(false, &mut buffer).map(|nets| nets.into_iter().map(|net| HostNetwork { id: net.id, rx_bytes: net.rx_bytes, tx_bytes: net.tx_bytes }).collect()),
        gpu: None,
    }
}

const CPUINFO_LIMIT: usize = 1_048_576;
const OS_RELEASE_LIMIT: usize = 16_384;

fn uname_field(field: &[libc::c_char], limit: usize) -> Option<String> {
    let bytes: Vec<u8> = field.iter().take_while(|byte| **byte != 0).map(|byte| *byte as u8).collect();
    clean_text(&String::from_utf8_lossy(&bytes), limit)
}

pub fn system_info() -> Option<SystemInfo> {
    let mut name: libc::utsname = unsafe { std::mem::zeroed() };
    if unsafe { libc::uname(&mut name) } != 0 {
        return None;
    }
    let mut buffer = Vec::with_capacity(CPUINFO_LIMIT);
    read_bounded(Path::new("/proc/cpuinfo"), &mut buffer, CPUINFO_LIMIT).ok()?;
    let mut release = Vec::with_capacity(OS_RELEASE_LIMIT);
    let max_mhz = read_counter("/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq", &mut release).and_then(|khz| u32::try_from(khz / 1000).ok()).filter(|mhz| *mhz > 0);
    let cpu = parse_cpuinfo(&buffer, max_mhz)?;
    let os = ["/etc/os-release", "/usr/lib/os-release"]
        .iter()
        .find_map(|path| read_bounded(Path::new(path), &mut release, OS_RELEASE_LIMIT).ok().and_then(|()| parse_os_release(&release)));
    Some(SystemInfo {
        agent: crate::VERSION.to_owned(),
        hostname: uname_field(&name.nodename, 64)?,
        os,
        kernel: uname_field(&name.release, 64)?,
        arch: uname_field(&name.machine, 16)?,
        cpu,
    })
}

#[derive(Debug, Default)]
pub struct Sampler {
    boot_id_read: bool,
    buffer: Vec<u8>,
    pressure: [Vec<u8>; 3],
    power: crate::linux_power::PowerSampler,
}

impl Sampler {
    pub fn sample(&mut self, scope: CollectionScope) -> Option<Sample> {
        let mono_ms = monotonic_ms()?;
        let at_ms = wall_ms()?;
        if !self.boot_id_read {
            boot_id()?;
            self.boot_id_read = true;
        }
        let seq = sequence_for(mono_ms);
        let mut sample = Sample::empty(seq, at_ms, mono_ms);
        let families = scope.families;
        let buffer = &mut self.buffer;

        if families.has(Family::Cpu) {
            match read_bounded(Path::new("/proc/stat"), buffer, CPU_LIMIT).ok().and_then(|()| parse_cpu(buffer)) {
                Some(cpu) => sample.cpu = Some(cpu),
                None => sample.mark_unavailable(Unavailable::Cpu),
            }
        }

        if families.has(Family::Mem) {
            match read_mem(buffer) {
                Some(mem) => sample.mem = Some(mem),
                None => sample.mark_unavailable(Unavailable::Mem),
            }
        }

        let (load, uptime_ms) = match system_facts() {
            Some(facts) => {
                sample.cpu_count = facts.cpu_count;
                (Some(facts.load), Some(facts.uptime_ms))
            }
            None => (None, None),
        };
        if families.has(Family::Load) {
            match load {
                Some(load) => sample.load = Some(load),
                None => sample.mark_unavailable(Unavailable::Load),
            }
        }
        if families.has(Family::Uptime) {
            match uptime_ms {
                Some(uptime_ms) => sample.uptime_ms = Some(uptime_ms),
                None => sample.mark_unavailable(Unavailable::Uptime),
            }
        }

        if families.has(Family::Disks) {
            match read_disks(buffer) {
                Some(disks) => sample.disks = Some(disks),
                None => sample.mark_unavailable(Unavailable::Disks),
            }
        }

        if families.has(Family::Nets) {
            match read_nets(scope.virtual_interfaces, buffer) {
                Some(nets) => sample.nets = Some(nets),
                None => sample.mark_unavailable(Unavailable::Nets),
            }
        }

        if families.has(Family::Psi) {
            match read_psi(&mut self.pressure) {
                Some(psi) => sample.psi = Some(psi),
                None => sample.mark_unavailable(Unavailable::Psi),
            }
        }

        if families.has(Family::Filesystems) {
            match read_filesystems(buffer, scope.virtual_filesystems) {
                Some(filesystems) => sample.filesystems = Some(filesystems),
                None => sample.mark_unavailable(Unavailable::Filesystems),
            }
        }

        if families.has(Family::Power) {
            sample.power = self.power.sample(Path::new("/sys/class/powercap"), Path::new("/sys/class/power_supply"));
        }

        if !sample.has_metrics() {
            return None;
        }
        Some(sample)
    }
}

pub fn boot_identity() -> Option<String> {
    boot_id()
}

#[cfg(test)]
mod tests {
    use super::{Sampler, sampled_interfaces};
    use crate::CollectionScope;
    use crate::families::Families;
    use std::cell::Cell;

    #[test]
    fn a_disabled_family_is_absent_and_not_unavailable() {
        let scope = CollectionScope { families: Families::parse(&["uptime".to_owned()]).unwrap(), ..CollectionScope::default() };
        let sample = Sampler::default().sample(scope).unwrap();
        assert!(sample.uptime_ms.is_some());
        assert_eq!(sample.unavailable, []);
        assert!(sample.cpu.is_none() && sample.load.is_none() && sample.mem.is_none() && sample.disks.is_none() && sample.nets.is_none());
        assert!(sample.psi.is_none() && sample.filesystems.is_none() && sample.power.is_none());
    }

    #[test]
    fn physical_interfaces_come_before_virtual_ones_in_name_order() {
        let names = ["veth9", "eth1", "lo", "br0", "eth0"].map(str::to_owned).to_vec();
        let physical = |name: &str| name.starts_with("eth");
        assert_eq!(sampled_interfaces(names.clone(), true, physical), ["eth0", "eth1", "br0", "veth9"]);
        assert_eq!(sampled_interfaces(names, false, physical), ["eth0", "eth1"]);
    }

    #[test]
    fn each_interface_is_classified_once() {
        let names: Vec<String> = (0..64).rev().map(|index| format!("veth{index}")).collect();
        let asked = Cell::new(0);
        let ordered = sampled_interfaces(names, true, |name| {
            asked.set(asked.get() + 1);
            name.ends_with('7')
        });
        assert_eq!(ordered.len(), 64);
        assert_eq!(asked.get(), 64);
    }
}
