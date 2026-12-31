use super::host::HostReading;
use super::model::{bounded_name, PressureLevel, ProcessScan};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PressureReading {
    pub mono_ms: u64,
    pub wall_ms: u64,
    pub level: PressureLevel,
    pub total_bytes: u64,
    pub available_bytes: Option<u64>,
    pub swap_in_bytes: Option<u64>,
    pub swap_out_bytes: Option<u64>,
}

/// Classifies Linux memory stall percentages over ten seconds. `full` counts only the time in which
/// no task could run, so runnable CPU-bound tasks hide a stall from it. `some` still shows that stall,
/// but a single stalled task raises it, so it needs scarce memory beside it.
#[cfg(any(target_os = "linux", test))]
fn memory_stall_level(some: Option<f64>, full: Option<f64>, available: Option<u64>, total: u64) -> PressureLevel {
    let scarce = available.is_some_and(|available| available < total / 5);
    match (some, full) {
        (_, Some(full)) if full >= 10.0 => PressureLevel::Critical,
        (Some(some), _) if some >= 20.0 && scarce => PressureLevel::Critical,
        (_, Some(full)) if full >= 2.0 => PressureLevel::Warn,
        (None, None) => PressureLevel::Unknown,
        _ => PressureLevel::Normal,
    }
}

#[cfg(target_os = "macos")]
mod imp {
    use super::*;
    use crate::awareness::model::ProcessSnapshot;
    use crate::model::MemoryPressure;

    pub fn monotonic_ms() -> Option<u64> {
        crate::macos::monotonic_ms()
    }

    pub fn wall_ms() -> Option<u64> {
        crate::macos::wall_ms()
    }

    pub fn boot_identity() -> Option<String> {
        crate::macos::boot_identity()
    }

    pub fn read_host() -> Option<HostReading> {
        Some(crate::macos::host_reading(monotonic_ms()?, wall_ms()?))
    }

    pub fn read_pressure() -> Option<PressureReading> {
        let mono_ms = monotonic_ms()?;
        let wall_ms = wall_ms()?;
        let mem = crate::macos::read_mem()?;
        let level = match mem.pressure {
            Some(MemoryPressure::Normal) => PressureLevel::Normal,
            Some(MemoryPressure::Warn) => PressureLevel::Warn,
            Some(MemoryPressure::Critical) => PressureLevel::Critical,
            None => PressureLevel::Unknown,
        };
        let (swap_in_bytes, swap_out_bytes) = match mem.swap_activity {
            Some(activity) => (Some(activity.swap_in), Some(activity.swap_out)),
            None => (None, None),
        };
        Some(PressureReading {
            mono_ms,
            wall_ms,
            level,
            total_bytes: mem.total,
            available_bytes: Some(mem.available),
            swap_in_bytes,
            swap_out_bytes,
        })
    }

    fn text_field(bytes: &[i8]) -> String {
        let raw: Vec<u8> = bytes.iter().take_while(|byte| **byte != 0).map(|byte| *byte as u8).collect();
        bounded_name(&String::from_utf8_lossy(&raw))
    }

    // From <sys/proc_info.h>.
    const PROC_ALL_PIDS: u32 = 1;
    const PROC_UID_ONLY: u32 = 4;

    /// The PIDs of `user`, by effective user, or every PID.
    fn list_pids(user: Option<u32>) -> Option<Vec<u32>> {
        let (kind, argument) = user.map_or((PROC_ALL_PIDS, 0), |user| (PROC_UID_ONLY, user));
        let mut capacity = 1024usize;
        for _ in 0..4 {
            let mut pids = vec![0 as libc::pid_t; capacity];
            let bytes = libc::c_int::try_from(std::mem::size_of_val(pids.as_slice())).ok()?;
            // SAFETY: the buffer holds `bytes` writable bytes and outlives the call.
            let written = unsafe { libc::proc_listpids(kind, argument, pids.as_mut_ptr().cast(), bytes) };
            if written <= 0 {
                return None;
            }
            let count = written as usize / std::mem::size_of::<libc::pid_t>();
            if count < capacity {
                return Some(pids[..count].iter().filter(|pid| **pid > 0).map(|pid| *pid as u32).collect());
            }
            capacity = capacity.saturating_mul(2);
        }
        None
    }

    struct Bsd {
        ppid: u32,
        pgid: u32,
        uid: u32,
        name: String,
        start_usec: u64,
    }

    fn bsd(pid: u32) -> Option<Bsd> {
        // SAFETY: proc_bsdinfo is a C struct of integers, for which zero bytes are valid.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        // SAFETY: the kernel writes at most `size` bytes, the size of `info`.
        let got = unsafe { libc::proc_pidinfo(pid as libc::c_int, libc::PROC_PIDTBSDINFO, 0, (&mut info as *mut libc::proc_bsdinfo).cast(), size) };
        if got != size {
            return None;
        }
        if info.pbi_pid != pid {
            return None;
        }
        let name = if info.pbi_name[0] != 0 { text_field(&info.pbi_name) } else { text_field(&info.pbi_comm) };
        let name = if name.is_empty() { text_field(&info.pbi_comm) } else { name };
        if name.is_empty() {
            return None;
        }
        let start_usec = info.pbi_start_tvsec.saturating_mul(1_000_000).saturating_add(info.pbi_start_tvusec);
        Some(Bsd { ppid: info.pbi_ppid, pgid: info.pbi_pgid, uid: info.pbi_uid, name, start_usec })
    }

    /// Claude Code and similar installers name each executable after its version, as in
    /// `claude/versions/2.1.0`. The directory says what the program is.
    pub fn versioned_program<'a>(path: &'a str, name: &str) -> Option<&'a str> {
        path.strip_suffix(name)?.strip_suffix("/versions/")?.rsplit('/').next().filter(|program| !program.is_empty())
    }

    /// Reads the path only for a name made of digits and dots, so that others cost no call.
    fn program_name(pid: u32, name: String) -> String {
        if !name.bytes().all(|byte| byte == b'.' || byte.is_ascii_digit()) {
            return name;
        }
        let mut path = [0_u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        // SAFETY: the kernel writes at most the given size, which is that of `path`.
        let length = unsafe { libc::proc_pidpath(pid as libc::c_int, path.as_mut_ptr().cast(), path.len() as u32) };
        let path = String::from_utf8_lossy(&path[..usize::try_from(length).unwrap_or(0)]);
        versioned_program(&path, &name).map(bounded_name).unwrap_or(name)
    }

    /// The `start` of the process that holds `pid` now, or None if it exited or cannot be read.
    pub fn process_start(pid: u32) -> Option<u64> {
        bsd(pid).map(|process| process.start_usec)
    }

    struct Rusage {
        /// When the process started, on the `mach_absolute_time` clock.
        started_ticks: u64,
        resident: Option<u64>,
        footprint: Option<u64>,
        cpu_time_ns: Option<u64>,
        disk_read: Option<u64>,
        disk_write: Option<u64>,
    }

    /// libproc reports task CPU time in Mach ticks, which are nanoseconds only on Intel.
    #[expect(deprecated, reason = "libc points to the mach2 crate; one call does not justify a dependency")]
    fn ticks_to_ns(ticks: u64) -> Option<u64> {
        static TIMEBASE: std::sync::OnceLock<Option<(u32, u32)>> = std::sync::OnceLock::new();
        let (numer, denom) = (*TIMEBASE.get_or_init(|| {
            let mut info = libc::mach_timebase_info { numer: 0, denom: 0 };
            // SAFETY: mach_timebase_info fills the provided struct and retains no pointer.
            let status = unsafe { libc::mach_timebase_info(&mut info) };
            (status == 0 && info.denom != 0).then_some((info.numer, info.denom))
        }))?;
        u64::try_from(u128::from(ticks) * u128::from(numer) / u128::from(denom)).ok()
    }

    #[expect(deprecated, reason = "libc points to the mach2 crate; one call does not justify a dependency")]
    fn ticks() -> u64 {
        // SAFETY: mach_absolute_time takes no arguments and has no preconditions.
        unsafe { libc::mach_absolute_time() }
    }

    fn rusage(pid: u32) -> Option<Rusage> {
        // SAFETY: rusage_info_v2 is a C struct of integers, for which zero bytes are valid.
        let mut info: libc::rusage_info_v2 = unsafe { std::mem::zeroed() };
        // SAFETY: RUSAGE_INFO_V2 makes the kernel write one rusage_info_v2, the type of `info`.
        let result = unsafe { libc::proc_pid_rusage(pid as libc::c_int, libc::RUSAGE_INFO_V2, (&mut info as *mut libc::rusage_info_v2).cast()) };
        if result != 0 || info.ri_proc_start_abstime == 0 {
            return None;
        }
        Some(Rusage {
            started_ticks: info.ri_proc_start_abstime,
            resident: Some(info.ri_resident_size),
            footprint: Some(info.ri_phys_footprint),
            cpu_time_ns: ticks_to_ns(info.ri_user_time.saturating_add(info.ri_system_time)),
            disk_read: Some(info.ri_diskio_bytesread),
            disk_write: Some(info.ri_diskio_byteswritten),
        })
    }

    fn taskinfo(pid: u32) -> Option<(u64, Option<u64>)> {
        // SAFETY: proc_taskinfo is a C struct of integers, for which zero bytes are valid.
        let mut info: libc::proc_taskinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_taskinfo>() as libc::c_int;
        // SAFETY: the kernel writes at most `size` bytes, the size of `info`.
        let got = unsafe { libc::proc_pidinfo(pid as libc::c_int, libc::PROC_PIDTASKINFO, 0, (&mut info as *mut libc::proc_taskinfo).cast(), size) };
        (got == size).then(|| (info.pti_resident_size, ticks_to_ns(info.pti_total_user.saturating_add(info.pti_total_system))))
    }

    pub fn scan_processes() -> Option<ProcessScan> {
        let started = std::time::Instant::now();
        let mono_ms = monotonic_ms()?;
        let wall_ms = wall_ms()?;
        let scan_ticks = ticks();
        let listed = list_pids(None)?.len() as u32;
        // SAFETY: geteuid takes no arguments and cannot fail.
        let user = unsafe { libc::geteuid() };
        // The kernel lets only root read another user's process.
        let pids = list_pids((user != 0).then_some(user))?;
        let mut denied = listed.saturating_sub(pids.len() as u32);
        let mut processes = Vec::with_capacity(pids.len());
        for pid in pids {
            let Some(process) = bsd(pid) else {
                denied += 1;
                continue;
            };
            let rusage = rusage(pid);
            let task = if rusage.is_none() { taskinfo(pid) } else { None };
            // A process that started before this scan held the PID through both reads.
            let same = rusage.as_ref().is_some_and(|info| info.started_ticks < scan_ticks) || process_start(pid) == Some(process.start_usec);
            if !same {
                denied += 1;
                continue;
            }
            let (resident_bytes, footprint_bytes, cpu_time_ns, disk_read_bytes, disk_write_bytes) = match rusage {
                Some(info) => (info.resident, info.footprint, info.cpu_time_ns, info.disk_read, info.disk_write),
                None => match task {
                    Some((resident, cpu)) => (Some(resident), None, cpu, None, None),
                    None => {
                        denied += 1;
                        (None, None, None, None, None)
                    }
                },
            };
            processes.push(ProcessSnapshot {
                pid,
                ppid: process.ppid,
                pgid: process.pgid,
                uid: process.uid,
                start: process.start_usec,
                name: program_name(pid, process.name),
                footprint_bytes,
                resident_bytes,
                peak_bytes: None,
                cpu_time_ns,
                disk_read_bytes,
                disk_write_bytes,
            });
        }
        let elapsed_ms = started.elapsed().as_millis() as u64;
        Some(ProcessScan { mono_ms, wall_ms, listed, denied, elapsed_ms, processes, complete: denied == 0 })
    }

}

#[cfg(target_os = "linux")]
mod imp {
    use super::*;
    use crate::awareness::model::ProcessSnapshot;
    use rustix::fs::{fstat, open, openat, Mode, OFlags};
    use std::fs;
    use std::io::Read;
    use std::os::fd::OwnedFd;
    use std::time::{Instant, SystemTime, UNIX_EPOCH};

    pub fn monotonic_ms() -> Option<u64> {
        // SAFETY: timespec is a C struct of integers, for which zero bytes are valid.
        let mut value: libc::timespec = unsafe { std::mem::zeroed() };
        // SAFETY: clock_gettime fills the provided struct and retains no pointer.
        let status = unsafe { libc::clock_gettime(libc::CLOCK_BOOTTIME, &mut value) };
        if status != 0 || value.tv_sec < 0 {
            return None;
        }
        Some((value.tv_sec as u64).checked_mul(1000)?.checked_add(value.tv_nsec as u64 / 1_000_000)?)
    }

    pub fn wall_ms() -> Option<u64> {
        u64::try_from(SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_millis()).ok()
    }

    pub fn boot_identity() -> Option<String> {
        crate::linux::boot_identity()
    }

    pub fn read_host() -> Option<HostReading> {
        Some(crate::linux::host_reading(monotonic_ms()?, wall_ms()?))
    }

    fn bounded(path: &str, limit: usize) -> Option<Vec<u8>> {
        let file = fs::File::open(path).ok()?;
        let mut bytes = Vec::with_capacity(limit.min(4096));
        file.take(limit as u64 + 1).read_to_end(&mut bytes).ok()?;
        (bytes.len() <= limit).then_some(bytes)
    }

    fn parse_meminfo(bytes: &[u8]) -> (Option<u64>, Option<u64>, Option<u64>) {
        let text = std::str::from_utf8(bytes).ok().unwrap_or("");
        let mut total = None;
        let mut available = None;
        let mut swap_free = None;
        for line in text.lines() {
            let mut parts = line.split_whitespace();
            let key = parts.next().unwrap_or("");
            let value = parts.next().and_then(|value| value.parse::<u64>().ok());
            match key {
                "MemTotal:" => total = value.map(|value| value.saturating_mul(1024)),
                "MemAvailable:" => available = value.map(|value| value.saturating_mul(1024)),
                "SwapFree:" => swap_free = value.map(|value| value.saturating_mul(1024)),
                _ => {}
            }
        }
        (total, available, swap_free)
    }

    fn psi_avg10(text: &str, kind: &str) -> Option<f64> {
        let line = text.lines().find(|line| line.starts_with(kind))?;
        let field = line.split_whitespace().find(|field| field.starts_with("avg10="))?;
        field.strip_prefix("avg10=")?.parse().ok()
    }

    pub fn read_pressure() -> Option<PressureReading> {
        let mono_ms = monotonic_ms()?;
        let wall_ms = wall_ms()?;
        let meminfo = bounded("/proc/meminfo", 65_536)?;
        let (total_opt, available, _) = parse_meminfo(&meminfo);
        let total_bytes = total_opt?;
        let psi = bounded("/proc/pressure/memory", 4096).and_then(|bytes| String::from_utf8(bytes).ok());
        let (some, full) = match psi.as_deref() {
            Some(text) => (psi_avg10(text, "some"), psi_avg10(text, "full")),
            None => (None, None),
        };
        let level = super::memory_stall_level(some, full, available, total_bytes);
        Some(PressureReading {
            mono_ms,
            wall_ms,
            level,
            total_bytes,
            available_bytes: available,
            swap_in_bytes: None,
            swap_out_bytes: None,
        })
    }

    fn parse_stat(bytes: &[u8]) -> Option<(String, u32, u32, u64, u64, u64)> {
        let text = std::str::from_utf8(bytes).ok()?;
        let open = text.find('(')?;
        let close = text.rfind(')')?;
        let name = bounded_name(&text[open + 1..close]);
        let rest = text.get(close + 2..)?;
        let mut fields = rest.split_whitespace().skip(1);
        let ppid = fields.next()?.parse().ok()?;
        let pgid = fields.next()?.parse().ok()?;
        let utime: u64 = fields.nth(8)?.parse().ok()?;
        let stime: u64 = fields.next()?.parse().ok()?;
        let starttime: u64 = fields.nth(6)?.parse().ok()?;
        let rss_pages: u64 = fields.nth(1)?.parse().ok()?;
        // SAFETY: sysconf takes no pointers.
        let ticks = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        let ticks = if ticks > 0 { ticks as u64 } else { 100 };
        // SAFETY: sysconf takes no pointers.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        let page = if page > 0 { page as u64 } else { 4096 };
        let cpu_ns = utime.saturating_add(stime).saturating_mul(1_000_000_000 / ticks);
        Some((name, ppid, pgid, starttime, rss_pages.saturating_mul(page), cpu_ns))
    }

    /// The peak needs a second file for each process, so only processes this large report one.
    const PEAK_FLOOR_BYTES: u64 = 256 * 1024 * 1024;

    fn status_peak(bytes: &[u8]) -> Option<u64> {
        let text = std::str::from_utf8(bytes).ok()?;
        let line = text.lines().find_map(|line| line.strip_prefix("VmHWM:"))?;
        line.split_whitespace().next()?.parse::<u64>().ok().map(|kb| kb.saturating_mul(1024))
    }

    /// procfs returns a whole record in one read when the buffer has room for it.
    fn read_record<'a>(directory: &OwnedFd, name: &str, buffer: &'a mut [u8]) -> Option<&'a [u8]> {
        let mut file = fs::File::from(openat(directory, name, OFlags::RDONLY | OFlags::CLOEXEC, Mode::empty()).ok()?);
        let count = file.read(buffer).ok()?;
        (count > 0 && count < buffer.len()).then(|| &buffer[..count])
    }

    /// An open `/proc/PID` stays bound to the process it was opened for: once that process is gone,
    /// lookups through it fail even if the PID has been reused. Every field therefore describes one process.
    fn read_process(pid: u32, buffer: &mut [u8]) -> Option<ProcessSnapshot> {
        let directory = open(format!("/proc/{pid}"), OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC, Mode::empty()).ok()?;
        let uid = fstat(&directory).ok()?.st_uid;
        let (name, ppid, pgid, start, resident, cpu_ns) = parse_stat(read_record(&directory, "stat", buffer)?)?;
        let peak_bytes = if resident >= PEAK_FLOOR_BYTES { read_record(&directory, "status", buffer).and_then(status_peak) } else { None };
        Some(ProcessSnapshot {
            pid,
            ppid,
            pgid,
            uid,
            start,
            name,
            footprint_bytes: None,
            resident_bytes: Some(resident),
            peak_bytes,
            cpu_time_ns: Some(cpu_ns),
            disk_read_bytes: None,
            disk_write_bytes: None,
        })
    }

    pub fn scan_processes() -> Option<ProcessScan> {
        let started = Instant::now();
        let mono_ms = monotonic_ms()?;
        let wall_ms = wall_ms()?;
        let entries = fs::read_dir("/proc").ok()?;
        let mut pids: Vec<u32> = Vec::new();
        for entry in entries.flatten() {
            if let Some(pid) = entry.file_name().to_str().and_then(|name| name.parse::<u32>().ok()) {
                pids.push(pid);
            }
        }
        let listed = pids.len() as u32;
        let mut denied = 0u32;
        let mut processes = Vec::with_capacity(pids.len());
        let mut buffer = [0u8; 8192];
        for pid in pids {
            match read_process(pid, &mut buffer) {
                Some(process) => processes.push(process),
                None => denied += 1,
            }
        }
        let elapsed_ms = started.elapsed().as_millis() as u64;
        Some(ProcessScan { mono_ms, wall_ms, listed, denied, elapsed_ms, processes, complete: denied == 0 })
    }

    #[test]
    fn an_open_process_directory_cannot_be_read_after_its_process_is_gone() {
        let mut child = std::process::Command::new("sleep").arg("60").spawn().unwrap();
        let mut buffer = [0u8; 8192];
        let directory = open(format!("/proc/{}", child.id()), OFlags::PATH | OFlags::DIRECTORY | OFlags::CLOEXEC, Mode::empty()).unwrap();
        assert!(read_record(&directory, "stat", &mut buffer).and_then(parse_stat).is_some());
        let live = read_process(child.id(), &mut buffer).unwrap();
        assert_eq!((live.ppid, live.uid), (std::process::id(), rustix::process::geteuid().as_raw()));
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(read_record(&directory, "stat", &mut buffer).is_none() && read_process(live.pid, &mut buffer).is_none());
    }
}

pub use imp::{boot_identity, monotonic_ms, read_host, read_pressure, scan_processes, wall_ms};
#[cfg(target_os = "macos")]
pub use imp::process_start;

pub trait Source: Send + Sync {
    fn monotonic_ms(&self) -> Option<u64>;
    fn wall_ms(&self) -> Option<u64>;
    fn boot_identity(&self) -> Option<String>;
    fn read_pressure(&self) -> Option<PressureReading>;
    fn scan_processes(&self) -> Option<ProcessScan>;
    fn read_host(&self) -> Option<HostReading>;
}

pub struct PlatformSource;

impl Source for PlatformSource {
    fn monotonic_ms(&self) -> Option<u64> {
        monotonic_ms()
    }

    fn wall_ms(&self) -> Option<u64> {
        wall_ms()
    }

    fn boot_identity(&self) -> Option<String> {
        boot_identity()
    }

    fn read_pressure(&self) -> Option<PressureReading> {
        read_pressure()
    }

    fn scan_processes(&self) -> Option<ProcessScan> {
        scan_processes()
    }

    fn read_host(&self) -> Option<HostReading> {
        read_host()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_reading_is_consistent_with_itself() {
        let reading = read_host().unwrap();
        let (cpu, cores, memory) = (reading.cpu.unwrap(), reading.cores.unwrap(), reading.memory.unwrap());
        assert!(!cores.is_empty() && cpu.user + cpu.system + cpu.idle > 0);
        assert!(reading.performance_cores.is_none_or(|fast| (fast as usize) < cores.len()));
        assert!(memory.available_bytes <= memory.total_bytes && memory.swap_used_bytes <= memory.swap_total_bytes);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn an_executable_named_after_its_version_is_called_by_its_program() {
        assert_eq!(imp::versioned_program("/Users/a/.local/share/claude/versions/2.1.0", "2.1.0"), Some("claude"));
        assert_eq!(imp::versioned_program("/Users/a/claude/2.1.0", "2.1.0"), None);
        assert_eq!(imp::versioned_program("/versions/2.1.0", "2.1.0"), None);
        assert_eq!(imp::versioned_program("", "2.1.0"), None, "the process exited");

        let versions = std::env::temp_dir().join(format!("demo-{}/versions", std::process::id()));
        std::fs::create_dir_all(&versions).unwrap();
        std::fs::copy("/bin/sleep", versions.join("2.1.0")).unwrap();
        let mut child = std::process::Command::new(versions.join("2.1.0")).arg("60").spawn().unwrap();
        let name = scan_processes().unwrap().processes.into_iter().find(|process| process.pid == child.id()).map(|process| process.name);
        child.kill().unwrap();
        child.wait().unwrap();
        std::fs::remove_dir_all(versions.parent().unwrap()).unwrap();
        assert_eq!(name, Some(format!("demo-{}", std::process::id())));
    }

    #[test]
    fn a_stall_hidden_from_full_by_busy_cpus_is_critical_only_when_memory_is_scarce() {
        let level = |some, full, available| memory_stall_level(Some(some), Some(full), Some(available), 990);
        assert_eq!(level(33.96, 9.34, 94), PressureLevel::Critical);
        assert_eq!(level(78.63, 3.97, 108), PressureLevel::Critical);
        assert_eq!(level(33.96, 9.34, 197), PressureLevel::Critical);
        assert_eq!(level(33.96, 9.34, 198), PressureLevel::Warn);
        assert_eq!(level(33.96, 9.34, 866), PressureLevel::Warn);
        assert_eq!(level(33.96, 0.0, 866), PressureLevel::Normal);
        assert_eq!(level(19.9, 9.9, 94), PressureLevel::Warn);
        assert_eq!(level(12.0, 10.0, 866), PressureLevel::Critical);
        assert_eq!(level(0.0, 0.0, 94), PressureLevel::Normal);
        assert_eq!(memory_stall_level(None, None, Some(94), 990), PressureLevel::Unknown);
    }

    #[test]
    fn own_process_reports_kernel_start_time_and_cpu_time_in_nanoseconds() {
        let read = || scan_processes().unwrap().processes.into_iter().find(|process| process.pid == std::process::id()).unwrap();
        let cpu = |clock| {
            let mut value = libc::timespec { tv_sec: 0, tv_nsec: 0 };
            // SAFETY: clock_gettime fills the provided timespec.
            assert_eq!(unsafe { libc::clock_gettime(clock, &mut value) }, 0);
            value.tv_sec as u64 * 1_000_000_000 + value.tv_nsec as u64
        };
        let until = cpu(libc::CLOCK_PROCESS_CPUTIME_ID) + 200_000_000;
        while cpu(libc::CLOCK_PROCESS_CPUTIME_ID) < until {
            std::hint::black_box(0);
        }
        let before = cpu(libc::CLOCK_PROCESS_CPUTIME_ID);
        let process = read();
        let after = cpu(libc::CLOCK_PROCESS_CPUTIME_ID);
        let reported = process.cpu_time_ns.unwrap();
        let slack = 30_000_000;
        assert!(reported + slack >= before && reported <= after + slack, "reported {reported}, expected {before}..{after}");
        assert_eq!(read().start, process.start);
        #[cfg(target_os = "macos")]
        assert!(process.start / 1_000 <= wall_ms().unwrap() && process.start / 1_000 > wall_ms().unwrap() - 86_400_000);
    }
}
