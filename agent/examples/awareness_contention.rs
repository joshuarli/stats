//! Resource-awareness contention check: drives a shipped Linux agent while a disposable VM is short of
//! CPU, memory or both, and fails when a warning is missed, late, duplicated or invented.
//!
//! Usage: cargo run --release --example awareness_contention -- pressure|growth [CYCLES] [AGENT_BINARY]
//!
//! On the host this program boots a 2-CPU VM whose memory and disk rate are capped, and stops it on exit
//! or after an hour. The same program, built for Linux, is the VM's init process. A separate locked,
//! high-priority process reads the kernel's pressure figures every 100 ms, so the reference time of an
//! episode does not come from the agent.

use stats::runtime::install_signal_handlers;
use std::error::Error;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::{Duration, Instant};

/// Starts a console line meant for the host.
const MARK: &str = "@@";
const PASSED: &str = "end passed";
const FAILED: &str = "end failed";
/// Read by the agent at start, whatever its endpoint.
const CERTIFICATES: &str = "etc/ssl/certs/ca-certificates.crt";
const TIME_LIMIT: Duration = Duration::from_secs(3600);
const USAGE: &str = "usage: awareness_contention pressure|growth [CYCLES] [AGENT_BINARY]";

fn main() -> ExitCode {
    #[cfg(target_os = "linux")]
    {
        let mut arguments = std::env::args().skip(1);
        if arguments.next().as_deref() == Some("worker") {
            guest::worker(&arguments.collect::<Vec<_>>());
        }
        if std::process::id() == 1 {
            guest::run();
        }
    }
    match host() {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::FAILURE,
        Err(error) => {
            eprintln!("awareness_contention: {error}");
            ExitCode::from(2)
        }
    }
}

struct Machine(Child);

impl Drop for Machine {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn host() -> Result<bool, Box<dyn Error>> {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let profile = arguments.first().ok_or(USAGE)?;
    let memory = match profile.as_str() {
        "pressure" => "1024",
        "growth" => "4096",
        _ => return Err(USAGE.into()),
    };
    let cycles: u32 = arguments.get(1).map_or(Ok(5), |value| value.parse()).map_err(|_| USAGE)?;
    if cycles == 0 {
        return Err(USAGE.into());
    }
    let arch = std::env::consts::ARCH;
    let (platform, machine, console) = match arch {
        "aarch64" => ("linux/arm64", "virt", "ttyAMA0"),
        "x86_64" => ("linux/amd64", "q35", "ttyS0"),
        _ => return Err(format!("unsupported architecture: {arch}").into()),
    };
    let accelerator = if cfg!(target_os = "macos") { "hvf" } else { "kvm" };
    let package = Path::new(env!("CARGO_MANIFEST_DIR"));
    let target = format!("{arch}-unknown-linux-musl");
    let agent = arguments.get(2).map_or_else(|| package.join(format!("dist/stats-{}-{target}", env!("CARGO_PKG_VERSION"))), PathBuf::from);
    let agent_binary = fs::read(&agent).map_err(|error| format!("{}: {error}; build it with make agent-build", agent.display()))?;

    let work = package.parent().ok_or("the package has no parent directory")?.join(".work/tmp/awareness-contention");
    if work.exists() {
        fs::remove_dir_all(&work)?;
    }
    fs::create_dir_all(&work)?;
    let stop = install_signal_handlers().map_err(|error| error.to_string())?;

    succeed(
        Command::new("cargo")
            .args(["build", "--release", "--example", "awareness_contention", "--target", &target])
            .current_dir(package)
            // The linker that Rust ships links this target from any host.
            .env(format!("CARGO_TARGET_{}_LINKER", target.replace('-', "_").to_uppercase()), "rust-lld")
            .env("CARGO_ENCODED_RUSTFLAGS", "-Clink-self-contained=yes"),
    )?;
    let guest = fs::read(package.join("target").join(&target).join("release/examples/awareness_contention"))?;
    let modules = fetch_packages(&work, platform)?;
    let certificates = fs::read(work.join(CERTIFICATES))?;
    write_initramfs(&work.join("initramfs"), &guest, &agent_binary, &certificates, &modules)?;
    File::create(work.join("disk"))?.set_len(1 << 30)?;

    succeed(Command::new("sha256sum").arg(&agent))?;
    if stop.requested() {
        return Err("interrupted".into());
    }
    let mut vm = Machine(
        Command::new(format!("qemu-system-{arch}"))
            .args(["-M", machine, "-accel", accelerator, "-cpu", "host", "-smp", "2", "-m", memory, "-nographic", "-no-reboot", "-nic", "none"])
            .arg("-kernel")
            .arg(work.join("boot/vmlinuz-virt"))
            .arg("-initrd")
            .arg(work.join("initramfs"))
            .args(["-append", &format!("console={console} quiet psi=1 panic=-1 contention={profile},{cycles}")])
            .args(["-drive", &format!("file={},if=virtio,format=raw,cache=none,throttling.iops-total=2000", work.join("disk").display())])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .spawn()?,
    );
    let output = vm.0.stdout.take().ok_or("the VM has no console")?;
    let mut log = File::create(work.join("console"))?;
    let (sender, lines) = mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(output).split(b'\n') {
            let Ok(line) = line else { break };
            if sender.send(String::from_utf8_lossy(&line).trim_end().to_owned()).is_err() {
                break;
            }
        }
    });
    let deadline = Instant::now() + TIME_LIMIT;
    let mut verdict = None;
    loop {
        match lines.recv_timeout(Duration::from_millis(500)) {
            Ok(line) => {
                writeln!(log, "{line}")?;
                if let Some((_, result)) = line.split_once(MARK) {
                    println!("{result}");
                    match result {
                        PASSED => verdict = Some(true),
                        FAILED => verdict = Some(false),
                        _ => {}
                    }
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
            Err(RecvTimeoutError::Timeout) => {}
        }
        if stop.requested() {
            return Err("interrupted".into());
        }
        if Instant::now() > deadline {
            return Err("the VM exceeded its time limit".into());
        }
    }
    fs::remove_file(work.join("disk"))?;
    verdict.ok_or_else(|| format!("the VM stopped without a verdict; see {}", work.join("console").display()).into())
}

fn succeed(command: &mut Command) -> Result<(), Box<dyn Error>> {
    let status = command.status().map_err(|error| format!("{}: {error}", command.get_program().display()))?;
    if status.success() { Ok(()) } else { Err(format!("{}: {status}", command.get_program().display()).into()) }
}

/// Unpacks Alpine's VM kernel and CA bundle into `work` and returns the kernel's virtio modules.
fn fetch_packages(work: &Path, platform: &str) -> Result<Vec<PathBuf>, Box<dyn Error>> {
    succeed(Command::new("docker").args(["run", "--rm", "--platform", platform, "-w", "/out", "-v"]).arg(format!("{}:/out", work.display())).args(["alpine:3.22", "apk", "--no-cache", "fetch", "-q", "linux-virt", "ca-certificates-bundle"]))?;
    for entry in fs::read_dir(work)? {
        let path = entry?.path();
        if path.extension().is_some_and(|extension| extension == "apk") {
            succeed(Command::new("tar").arg("-xzf").arg(path).arg("-C").arg(work).stderr(Stdio::null()))?;
        }
    }
    let mut modules = Vec::new();
    let mut directories = vec![work.join("lib/modules")];
    while let Some(directory) = directories.pop() {
        for entry in fs::read_dir(directory)? {
            let path = entry?.path();
            if path.is_dir() {
                directories.push(path);
            } else if path.file_name().and_then(|name| name.to_str()).is_some_and(|name| name.starts_with("virtio") && name.ends_with(".ko.gz")) {
                succeed(Command::new("gunzip").arg(&path))?;
                modules.push(path.with_extension(""));
            }
        }
    }
    Ok(modules)
}

/// Writes the uncompressed newc archive that the kernel unpacks as its root file system.
fn write_initramfs(path: &Path, guest: &[u8], agent: &[u8], certificates: &[u8], modules: &[PathBuf]) -> Result<(), Box<dyn Error>> {
    const DIRECTORY: u32 = 0o040_755;
    const EXECUTABLE: u32 = 0o100_755;
    let mut archive = Vec::new();
    let mut inode = 0;
    let mut add = |name: &str, mode: u32, data: &[u8]| {
        inode += 1;
        let links = 1;
        archive.extend_from_slice(format!("070701{inode:08x}{mode:08x}{0:08x}{0:08x}{links:08x}{0:08x}{1:08x}{0:08x}{0:08x}{0:08x}{0:08x}{2:08x}{0:08x}{name}\0", 0, data.len(), name.len() + 1).as_bytes());
        archive.resize(archive.len().next_multiple_of(4), 0);
        archive.extend_from_slice(data);
        archive.resize(archive.len().next_multiple_of(4), 0);
    };
    for directory in ["dev", "etc", "etc/ssl", "etc/ssl/certs", "etc/stats", "modules", "proc", "root", "run", "sys", "usr", "usr/local", "usr/local/bin"] {
        add(directory, DIRECTORY, &[]);
    }
    add("init", EXECUTABLE, guest);
    add("usr/local/bin/stats", EXECUTABLE, agent);
    add(CERTIFICATES, EXECUTABLE, certificates);
    for module in modules {
        let name = module.file_name().and_then(|name| name.to_str()).ok_or("a module has no name")?;
        add(&format!("modules/{name}"), EXECUTABLE, &fs::read(module)?);
    }
    add("TRAILER!!!", 0, &[]);
    fs::write(path, archive)?;
    Ok(())
}

#[cfg(target_os = "linux")]
mod guest {
    use super::{FAILED, MARK, PASSED};
    use stats::awareness::model::{CoverageView, Operation, Owner, RegistrationInput, Request, RuleKind, Transition, WarningView};
    use stats::awareness::server::{call, follow};
    use std::ffi::CString;
    use std::fs::{self, File, OpenOptions};
    use std::io::{Read, Seek, SeekFrom, Write};
    use std::net::TcpListener;
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::{FileExt, OpenOptionsExt};
    use std::os::unix::net::UnixStream;
    use std::path::Path;
    use std::process::{Child, Command};
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::{Arc, Condvar, Mutex};
    use std::thread::{self, sleep};
    use std::time::Duration;

    const STATS: &str = "/usr/local/bin/stats";
    const RUNTIME: &str = "/run/awareness";
    const STATE: &str = "/run/awareness/stats";
    const SOCKET: &str = "/run/awareness/stats/awareness-v1.sock";
    const FILLER: &str = "/run/awareness/stats/filler";
    const FIGURES: &str = "/run/figures";
    const DISK: &str = "/dev/vda";
    /// The documented critical rule.
    const CRITICAL_FULL: f64 = 10.0;
    const CRITICAL_SOME: f64 = 20.0;
    const RECEIPT_LIMIT: f64 = 5.0;
    const RECEIPT_TIMEOUT: f64 = 90.0;
    const RECOVERY_TIMEOUT: f64 = 150.0;
    /// The reference and the agent read a figure that moves every 2 s at different moments.
    const REFERENCE_SKEW: f64 = 0.5;
    /// Three one-minute windows of growth, plus the scans at either end.
    const GROWTH_RECEIPT_TIMEOUT: f64 = 200.0;
    const GROWTH_MIB_PER_MINUTE: u64 = 700;
    const GROWTH_MIB: u64 = 2940;
    const GROWTH_STEP_MIB: u64 = 8;
    const FREE_MIB: u64 = 140;
    const THRASH_MIB: usize = 260;
    const THRASHERS: usize = 24;
    const SPINNERS: usize = 16;
    const MIB: usize = 1 << 20;
    const PAGE: usize = 4096;

    macro_rules! report {
        ($($field:tt)*) => {
            println!("{MARK}at={:.2} {}", now(), format_args!($($field)*))
        };
    }

    fn now() -> f64 {
        let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
        // SAFETY: clock_gettime writes one timespec to a live local.
        unsafe { libc::clock_gettime(libc::CLOCK_BOOTTIME, &raw mut time) };
        time.tv_sec as f64 + time.tv_nsec as f64 / 1e9
    }

    fn pause_forever() -> ! {
        loop {
            thread::park();
        }
    }

    fn seconds(value: Option<f64>) -> String {
        value.map_or_else(|| "none".to_owned(), |value| format!("{value:.2}"))
    }

    fn available_mib() -> u64 {
        kib_field(&fs::read_to_string("/proc/meminfo").unwrap(), "MemAvailable:").unwrap() / 1024
    }

    fn kib_field(text: &str, name: &str) -> Option<u64> {
        text.lines().find_map(|line| line.strip_prefix(name))?.split_whitespace().next()?.parse().ok()
    }

    /// Figures the reference process publishes in shared memory, as f64 bits.
    #[repr(C)]
    struct Figures {
        some: AtomicU64,
        full: AtomicU64,
        low_mib: AtomicU64,
        /// When the figures first met the critical rule, or 0.
        crossed: AtomicU64,
        /// Set by the check, cleared by the reference process once it starts again.
        reset: AtomicU64,
    }

    impl Figures {
        fn open() -> &'static Self {
            let file = OpenOptions::new().read(true).write(true).create(true).truncate(false).open(FIGURES).unwrap();
            file.set_len(PAGE as u64).unwrap();
            // SAFETY: the file holds one page, the mapping is never unmapped, a new page reads as zeros,
            // and every field is an atomic that both processes access only atomically.
            unsafe {
                let address = libc::mmap(std::ptr::null_mut(), PAGE, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_SHARED, file.as_raw_fd(), 0);
                assert_ne!(address, libc::MAP_FAILED);
                &*address.cast::<Self>()
            }
        }

        fn restart(&self) {
            self.reset.store(1, Ordering::SeqCst);
        }

        fn crossed(&self) -> Option<f64> {
            Some(load(&self.crossed)).filter(|at| *at > 0.0)
        }

        fn peaks(&self) -> String {
            format!("peak_some={:.2} peak_full={:.2} low_available_mib={:.0}", load(&self.some), load(&self.full), load(&self.low_mib))
        }
    }

    fn load(cell: &AtomicU64) -> f64 {
        f64::from_bits(cell.load(Ordering::SeqCst))
    }

    fn store(cell: &AtomicU64, value: f64) {
        cell.store(value.to_bits(), Ordering::SeqCst);
    }

    pub fn worker(arguments: &[String]) -> ! {
        let number = |index: usize| arguments[index].parse::<u64>().unwrap();
        if arguments[0] == "reference" {
            reference();
        }
        fs::write("/proc/self/oom_score_adj", "1000").unwrap();
        match arguments[0].as_str() {
            "exit" => std::process::exit(0),
            "spin" => loop {
                std::hint::spin_loop();
            },
            "churn" => loop {
                start("exit", 0).wait().unwrap();
            },
            "stream" => stream(),
            "thrash" => thrash(number(1)),
            "hold" => {
                let block = vec![1_u8; number(1) as usize * MIB];
                std::hint::black_box(&block);
                pause_forever()
            }
            "grow" => {
                let mut blocks = Vec::new();
                for _ in 0..GROWTH_MIB / GROWTH_STEP_MIB {
                    blocks.push(vec![1_u8; GROWTH_STEP_MIB as usize * MIB]);
                    std::hint::black_box(&blocks);
                    sleep(Duration::from_millis(60_000 * GROWTH_STEP_MIB / GROWTH_MIB_PER_MINUTE));
                }
                pause_forever()
            }
            other => panic!("unknown worker: {other}"),
        }
    }

    fn start(worker: &str, argument: u64) -> Child {
        Command::new("/proc/self/exe").args(["worker", worker, &argument.to_string()]).spawn().unwrap()
    }

    /// Publishes the peak figures and the first time they met the critical rule.
    fn reference() -> ! {
        let figures = Figures::open();
        let pressure = File::open("/proc/pressure/memory").unwrap();
        let memory = File::open("/proc/meminfo").unwrap();
        fs::write("/proc/self/oom_score_adj", "-1000").unwrap();
        // SAFETY: neither call takes a pointer.
        unsafe {
            assert_eq!(libc::mlockall(libc::MCL_CURRENT | libc::MCL_FUTURE), 0);
            assert_eq!(libc::setpriority(libc::PRIO_PROCESS, 0, -15), 0);
        }
        let mut buffer = [0_u8; PAGE];
        loop {
            if figures.reset.load(Ordering::SeqCst) != 0 {
                store(&figures.some, 0.0);
                store(&figures.full, 0.0);
                store(&figures.low_mib, f64::MAX);
                store(&figures.crossed, 0.0);
                figures.reset.store(0, Ordering::SeqCst);
            }
            let length = pressure.read_at(&mut buffer, 0).unwrap();
            let text = std::str::from_utf8(&buffer[..length]).unwrap();
            let average = |kind: &str| -> f64 { text.lines().find_map(|line| line.strip_prefix(kind)).unwrap().split_whitespace().next().unwrap().parse().unwrap() };
            let (some, full) = (average("some avg10="), average("full avg10="));
            let length = memory.read_at(&mut buffer, 0).unwrap();
            let text = std::str::from_utf8(&buffer[..length]).unwrap();
            let total = kib_field(text, "MemTotal:").unwrap() as f64;
            let available = kib_field(text, "MemAvailable:").unwrap() as f64;
            store(&figures.some, load(&figures.some).max(some));
            store(&figures.full, load(&figures.full).max(full));
            store(&figures.low_mib, load(&figures.low_mib).min(available / 1024.0));
            let critical = full >= CRITICAL_FULL || some >= CRITICAL_SOME && available < total / 10.0;
            if critical && figures.crossed().is_none() {
                store(&figures.crossed, now());
            }
            sleep(Duration::from_millis(100));
        }
    }

    /// Reuses slightly more file pages than fit in memory, so the kernel keeps evicting pages it needs again.
    fn thrash(seed: u64) -> ! {
        let disk = File::open(DISK).unwrap();
        // SAFETY: a read-only shared mapping of an open file that nothing writes or truncates.
        let area = unsafe { libc::mmap(std::ptr::null_mut(), THRASH_MIB * MIB, libc::PROT_READ, libc::MAP_SHARED, disk.as_raw_fd(), 0) };
        assert_ne!(area, libc::MAP_FAILED);
        let mut random = seed + 1;
        loop {
            random ^= random << 13;
            random ^= random >> 7;
            random ^= random << 17;
            let offset = (random >> 16) as usize % (THRASH_MIB * MIB);
            // SAFETY: offset is within the mapping, which is never unmapped.
            unsafe { area.cast::<u8>().add(offset).read_volatile() };
        }
    }

    /// Reads the disk through the page cache, which stays reclaimable.
    fn stream() -> ! {
        let mut disk = File::open(DISK).unwrap();
        let mut buffer = vec![0_u8; MIB];
        loop {
            if disk.read(&mut buffer).unwrap() == 0 {
                disk.seek(SeekFrom::Start(0)).unwrap();
            }
        }
    }

    /// Workers that are killed when the pool goes out of scope.
    #[derive(Default)]
    struct Pool(Vec<Child>);

    impl Pool {
        fn add(&mut self, count: usize, worker: &str) {
            self.0.extend((0..count).map(|index| start(worker, index as u64)));
        }

        /// Fills memory until only the pages the thrashers compete for remain.
        fn thrashing() -> Self {
            let mut pool = Self(vec![start("hold", available_mib().saturating_sub(FREE_MIB).max(16))]);
            pool.add(THRASHERS, "thrash");
            pool
        }
    }

    impl Drop for Pool {
        fn drop(&mut self) {
            for child in &mut self.0 {
                let _ = child.kill();
            }
            for child in &mut self.0 {
                let _ = child.wait();
            }
        }
    }

    #[derive(Default)]
    struct Received {
        frames: Vec<f64>,
        events: Vec<(f64, WarningView)>,
    }

    /// An ordinary-priority follower, the way a waiting launcher receives warnings.
    #[derive(Default)]
    struct Supervisor {
        received: Mutex<Received>,
        changed: Condvar,
    }

    impl Supervisor {
        fn start() -> Arc<Self> {
            let supervisor = Arc::new(Self::default());
            let follower = Arc::clone(&supervisor);
            thread::spawn(move || {
                let mut after = None;
                loop {
                    let resume = after;
                    let _ = follow(Some(Path::new(SOCKET)), resume, |frame| {
                        let at = now();
                        let mut received = follower.received.lock().unwrap();
                        received.frames.push(at);
                        after = frame.cursor.or(after).max(frame.event.as_ref().map(|event| event.sequence));
                        received.events.extend(frame.event.clone().map(|event| (at, event)));
                        follower.changed.notify_all();
                        true
                    });
                    sleep(Duration::from_millis(250));
                }
            });
            supervisor
        }

        fn count(&self) -> usize {
            self.received.lock().unwrap().events.len()
        }

        /// Transitions received since `start`, each with its time after `origin`.
        fn transitions(&self, start: usize, origin: f64) -> String {
            let received = self.received.lock().unwrap();
            let items: Vec<String> = received.events[start..].iter().map(|(at, event)| format!("{}:{}:{}@{:.2}", event.rule.as_str(), event.id, event.transition.as_str(), at - origin)).collect();
            if items.is_empty() { "none".to_owned() } else { items.join(",") }
        }

        fn wait(&self, start: usize, rule: RuleKind, transitions: &[Transition], timeout: f64) -> Option<(f64, WarningView)> {
            let deadline = now() + timeout;
            let mut received = self.received.lock().unwrap();
            loop {
                if let Some(found) = received.events[start..].iter().find(|(_, event)| event.rule == rule && transitions.contains(&event.transition)) {
                    return Some(found.clone());
                }
                let remaining = deadline - now();
                if remaining <= 0.0 {
                    return None;
                }
                received = self.changed.wait_timeout(received, Duration::from_secs_f64(remaining.min(1.0))).unwrap().0;
            }
        }

        fn critical(&self, start: usize) -> Option<(f64, WarningView)> {
            self.wait(start, RuleKind::HostPressureCritical, &[Transition::Opening, Transition::Escalation], RECEIPT_TIMEOUT)
        }
    }

    /// Polls status the way a hook does, and keeps latency and sample ages.
    struct Ages {
        stop: Arc<AtomicBool>,
        poller: thread::JoinHandle<(Vec<[u64; 3]>, u32)>,
    }

    impl Ages {
        fn start() -> Self {
            let stop = Arc::new(AtomicBool::new(false));
            let stopped = Arc::clone(&stop);
            let poller = thread::spawn(move || {
                let (mut rows, mut failures) = (Vec::new(), 0);
                while !stopped.load(Ordering::SeqCst) {
                    let begin = now();
                    match status() {
                        Some((_, coverage)) => rows.push([((now() - begin) * 1000.0) as u64, coverage.pressure_age_ms, coverage.process_age_ms]),
                        None => failures += 1,
                    }
                    sleep(Duration::from_secs(1));
                }
                (rows, failures)
            });
            Self { stop, poller }
        }

        fn finish(self, profile: &str) {
            self.stop.store(true, Ordering::SeqCst);
            let (rows, failures) = self.poller.join().unwrap();
            let spread = |index: usize| {
                let mut values: Vec<u64> = rows.iter().map(|row| row[index]).collect();
                values.sort_unstable();
                values.last().map_or_else(|| "none".to_owned(), |max| format!("{}/{}/{max}", values[values.len() / 2], values[values.len() * 95 / 100]))
            };
            report!("ages profile={profile} polls={} failures={failures} p50/p95/max latency_ms={} pressure_age_ms={} process_age_ms={}", rows.len(), spread(0), spread(1), spread(2));
        }
    }

    /// Whether the collector calls its evidence stale, and its coverage.
    fn status() -> Option<(bool, CoverageView)> {
        let status = call(Some(Path::new(SOCKET)), &Request::new(Operation::Status)).ok()?.status?;
        Some((status.stale, status.coverage))
    }

    /// Accepts uploads and never answers.
    fn stalled_upload() -> u16 {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        thread::spawn(move || {
            let mut held = Vec::new();
            loop {
                held.push(listener.accept().unwrap());
            }
        });
        port
    }

    fn write_private(path: &str, text: &str) {
        OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path).unwrap().write_all(text.as_bytes()).unwrap();
    }

    fn start_agent(port: u16) -> Child {
        write_private("/etc/stats/token", &format!("nft_{}", "0".repeat(43)));
        write_private("/etc/stats/agent.json", &format!(r#"{{"endpoint":"http://127.0.0.1:{port}","hostId":"h_{}","tokenFile":"/etc/stats/token"}}"#, "0".repeat(32)));
        let agent = Command::new(STATS).args(["--config", "/etc/stats/agent.json"]).env_clear().env("XDG_RUNTIME_DIR", RUNTIME).env("HOME", "/root").spawn().unwrap();
        let deadline = now() + 60.0;
        while status().is_none() {
            assert!(now() < deadline, "the agent did not start");
            sleep(Duration::from_millis(200));
        }
        agent
    }

    fn usage(agent: &Child) -> String {
        let status = fs::read_to_string(format!("/proc/{}/status", agent.id())).unwrap();
        let stat = fs::read_to_string(format!("/proc/{}/stat", agent.id())).unwrap();
        let fields: Vec<&str> = stat.rsplit_once(')').unwrap().1.split_whitespace().collect();
        let ticks: u64 = fields[11].parse::<u64>().unwrap() + fields[12].parse::<u64>().unwrap();
        // SAFETY: sysconf takes no pointer.
        let rate = unsafe { libc::sysconf(libc::_SC_CLK_TCK) } as f64;
        let memory = |name| kib_field(&status, name).unwrap();
        let kills = kib_field(&fs::read_to_string("/proc/vmstat").unwrap(), "oom_kill ").unwrap();
        format!("rss_kib={} peak_rss_kib={} cpu_s={:.2} oom_kills={kills}", memory("VmRSS:"), memory("VmHWM:"), ticks as f64 / rate)
    }

    fn signal(agent: &Child, signal: libc::c_int) {
        // SAFETY: kill takes no pointer; the unreaped child keeps its PID.
        assert_eq!(unsafe { libc::kill(agent.id() as libc::pid_t, signal) }, 0);
    }

    fn fill_journal() {
        let mut filler = File::create(FILLER).unwrap();
        while filler.write_all(&[0; PAGE]).is_ok() {}
    }

    struct Check {
        supervisor: Arc<Supervisor>,
        figures: &'static Figures,
        agent: Child,
        port: u16,
        failed: bool,
    }

    impl Check {
        fn expect(&mut self, held: bool, what: &str) {
            if !held {
                self.failed = true;
                report!("failure {what}");
            }
        }

        /// A busy host with memory to spare must not warn.
        fn healthy_load(&mut self) {
            let start = self.supervisor.count();
            self.figures.restart();
            let mut load = Pool::default();
            load.add(SPINNERS, "spin");
            load.add(2, "stream");
            load.add(2, "churn");
            let begin = now();
            sleep(Duration::from_secs(90));
            drop(load);
            report!("healthy_load warned={} {}", self.supervisor.transitions(start, begin), self.figures.peaks());
            self.expect(self.supervisor.count() == start, "a busy host with free memory warned");
        }

        fn pressure_episodes(&mut self, profile: &str, cycles: usize, cpu: bool, everything: bool) {
            let mut background = Pool::default();
            if cpu {
                background.add(SPINNERS, "spin");
            }
            let mut slow_subscriber = None;
            if everything {
                background.add(2, "churn");
                fill_journal();
                let mut stream = UnixStream::connect(SOCKET).unwrap();
                stream.write_all(b"{\"version\":1,\"op\":\"follow\"}\n").unwrap();
                slow_subscriber = Some(stream);
            }
            let ages = Ages::start();
            for cycle in 0..cycles {
                let start = self.supervisor.count();
                self.figures.restart();
                let begin = now();
                let load = Pool::thrashing();
                let received = self.supervisor.critical(start).map(|(at, _)| at);
                // The stall figures keep rising after the first receipt; a short hold records how far.
                sleep(Duration::from_secs(5));
                drop(load);
                let eligible = self.figures.crossed();
                let recovered = received.and_then(|_| self.supervisor.wait(start, RuleKind::HostPressureCritical, &[Transition::Recovery], RECOVERY_TIMEOUT)).map(|(at, _)| at);
                let latency = received.zip(eligible).map(|(at, eligible)| at - eligible);
                report!(
                    "episode profile={profile} cycle={cycle} missed={} latency_s={} eligible_after_s={} received_after_s={} recovered_after_s={} {} transitions={}",
                    received.is_none(),
                    seconds(latency),
                    seconds(eligible.map(|at| at - begin)),
                    seconds(received.map(|at| at - begin)),
                    seconds(recovered.map(|at| at - begin)),
                    self.figures.peaks(),
                    self.supervisor.transitions(start, begin),
                );
                self.expect(latency.is_some_and(|latency| (-REFERENCE_SKEW..RECEIPT_LIMIT).contains(&latency)), "no warning within 5 s of critical pressure");
                self.expect(recovered.is_some(), "no recovery");
                sleep(Duration::from_secs(2));
            }
            ages.finish(profile);
            drop(background);
            drop(slow_subscriber);
            if everything {
                fs::remove_file(FILLER).unwrap();
            }
            report!("agent after={profile} {}", usage(&self.agent));
        }

        fn suspension(&mut self) {
            let start = self.supervisor.count();
            let load = Pool::thrashing();
            let opened = self.supervisor.critical(start).is_some();
            signal(&self.agent, libc::SIGSTOP);
            let stopped = now();
            let answered = status().is_some();
            sleep(Duration::from_secs(20));
            signal(&self.agent, libc::SIGCONT);
            let resumed = now();
            let mut first = None;
            while first.is_none() && now() < resumed + 30.0 {
                first = status();
            }
            let after = now() - resumed;
            sleep(Duration::from_secs(6));
            drop(load);
            let frames = self.supervisor.received.lock().unwrap().frames.iter().filter(|at| (stopped + 1.0..resumed).contains(at)).count();
            let stale = first.as_ref().map(|(stale, _)| *stale);
            report!("suspension opened={opened} answered_while_stopped={answered} frames_while_stopped={frames} first_status_after_s={after:.2} stale={stale:?} transitions={}", self.supervisor.transitions(start, stopped));
            self.expect(opened, "suspension: no warning of critical pressure");
            self.expect(stale == Some(true), "a resumed agent presented old samples as fresh");
        }

        fn restart(&mut self) {
            let start = self.supervisor.count();
            let load = Pool::thrashing();
            let opened = self.supervisor.critical(start).map(|(_, event)| event.id);
            sleep(Duration::from_secs(3));
            self.agent.kill().unwrap();
            self.agent.wait().unwrap();
            let killed = now();
            sleep(Duration::from_secs(5));
            self.agent = start_agent(self.port);
            let blind = now() - killed;
            sleep(Duration::from_secs(10));
            let mut request = Request::new(Operation::Warnings);
            request.active = Some(true);
            let active: Vec<String> = call(Some(Path::new(SOCKET)), &request).unwrap().warnings.unwrap_or_default().into_iter().map(|warning| warning.id).collect();
            drop(load);
            report!("restart opened={opened:?} blind_s={blind:.2} active={active:?} transitions={}", self.supervisor.transitions(start, killed));
            self.expect(opened.is_some_and(|id| active == [id]), "a restarted agent lost or duplicated the active warning");
        }

        fn growth(&mut self, cpu: bool) {
            let mut background = Pool::default();
            if cpu {
                background.add(SPINNERS, "spin");
            }
            let owner: Owner = deser_json::from_str(r#"{"run_id":"guest","agent":"contention"}"#).unwrap();
            let own_pid = std::process::id();
            let mut request = Request::new(Operation::Register);
            request.registration = Some(RegistrationInput { pid: own_pid, start: None, owner: Some(owner.clone()) });
            call(Some(Path::new(SOCKET)), &request).unwrap();
            let start_index = self.supervisor.count();
            let begin = now();
            let mut load = Pool(vec![start("grow", 0)]);
            let pid = load.0[0].id();
            let received = self.supervisor.wait(start_index, RuleKind::ProcessMemoryGrowth, &[Transition::Opening], GROWTH_RECEIPT_TIMEOUT);
            let alive = load.0[0].try_wait().unwrap().is_none();
            let names = |warning: &WarningView| warning.subject.as_ref().is_some_and(|subject| subject.key.pid == pid);
            let mut request = Request::new(Operation::Warnings);
            request.pid = Some(own_pid);
            let owner_query = call(Some(Path::new(SOCKET)), &request).unwrap().warnings.unwrap_or_default().iter().any(names);
            let names_child = received.as_ref().is_some_and(|(_, warning)| names(warning));
            let names_owner = received.as_ref().is_some_and(|(_, warning)| warning.owner.as_ref() == Some(&owner));
            drop(load);
            drop(background);
            let ended = self.supervisor.wait(start_index, RuleKind::ProcessMemoryGrowth, &[Transition::Ended, Transition::Recovery], 180.0);
            report!(
                "growth cpu={cpu} received_after_s={} child_alive={alive} names_child={names_child} names_owner={names_owner} owner_query={owner_query} transitions={}",
                seconds(received.map(|(at, _)| at - begin)),
                self.supervisor.transitions(start_index, begin),
            );
            self.expect(alive && names_child && owner_query, "no growth warning for the child while it ran");
            self.expect(names_owner, "the growth warning does not name the registered owner");
            self.expect(ended.is_some(), "no end of the growth warning after the child exited");
        }
    }

    fn mount(kind: &str, target: &str, options: &str) {
        fs::create_dir_all(target).unwrap();
        let [kind, target, options] = [kind, target, options].map(|text| CString::new(text).unwrap());
        // SAFETY: every pointer is to a NUL-terminated string that outlives the call.
        assert_eq!(unsafe { libc::mount(kind.as_ptr(), target.as_ptr(), kind.as_ptr(), 0, options.as_ptr().cast()) }, 0, "mount {target:?}");
    }

    /// Loads modules until a pass adds none, which orders them by dependency.
    fn load_modules() {
        let mut waiting: Vec<_> = fs::read_dir("/modules").unwrap().map(|entry| entry.unwrap().path()).collect();
        loop {
            let before = waiting.len();
            waiting.retain(|path| {
                let module = File::open(path).unwrap();
                // SAFETY: the descriptor is open and the parameter string is NUL-terminated.
                unsafe { libc::syscall(libc::SYS_finit_module, module.as_raw_fd(), c"".as_ptr(), 0) != 0 }
            });
            if waiting.len() == before {
                return;
            }
        }
    }

    fn raise_loopback() {
        let socket = std::net::UdpSocket::bind("0.0.0.0:0").unwrap();
        // SAFETY: a zeroed ifreq is valid; the name is NUL-terminated and the socket is open.
        unsafe {
            let mut request: libc::ifreq = std::mem::zeroed();
            for (slot, byte) in request.ifr_name.iter_mut().zip(b"lo") {
                *slot = *byte as libc::c_char;
            }
            request.ifr_ifru.ifru_flags = libc::IFF_UP as libc::c_short;
            assert_eq!(libc::ioctl(socket.as_raw_fd(), libc::SIOCSIFFLAGS as _, &raw const request), 0);
        }
    }

    pub fn run() -> ! {
        mount("proc", "/proc", "");
        mount("sysfs", "/sys", "");
        mount("devtmpfs", "/dev", "");
        mount("tmpfs", "/run", "");
        load_modules();
        raise_loopback();
        // Holds the journal; small, so that it can be filled.
        mount("tmpfs", STATE, "size=1m,mode=0700");
        // The kernel passes unknown name=value parameters to init as environment.
        let contention = std::env::var("contention").unwrap();
        let (profile, cycles) = contention.split_once(',').unwrap();
        let cycles: usize = cycles.parse().unwrap();

        let _reference = start("reference", 0);
        let port = stalled_upload();
        let agent = start_agent(port);
        let mut check = Check { supervisor: Supervisor::start(), figures: Figures::open(), agent, port, failed: false };
        sleep(Duration::from_secs(5));
        report!("start profile={profile} available_mib={} {}", available_mib(), usage(&check.agent));
        let induced = if profile == "pressure" {
            check.healthy_load();
            check.pressure_episodes("memory", cycles, false, false);
            check.pressure_episodes("cpu-memory", cycles, true, false);
            check.pressure_episodes("combined", cycles, true, true);
            check.suspension();
            sleep(Duration::from_secs(60));
            check.restart();
            3 * cycles + 2
        } else {
            check.growth(false);
            check.growth(true);
            2
        };
        let mut opened: Vec<String> = check.supervisor.received.lock().unwrap().events.iter().map(|(_, event)| event.id.clone()).collect();
        opened.sort_unstable();
        opened.dedup();
        report!("episodes induced={induced} reported={}", opened.len());
        check.expect(opened.len() == induced, "the reported episodes are not the induced ones");
        let running = check.agent.try_wait().unwrap().is_none();
        check.expect(running, "the agent died");
        if running {
            report!("agent after=all {}", usage(&check.agent));
        }
        println!("{MARK}{}", if check.failed { FAILED } else { PASSED });
        // SAFETY: neither call takes a pointer.
        unsafe {
            libc::tcdrain(1);
            libc::reboot(libc::RB_POWER_OFF);
        }
        unreachable!("the VM is off")
    }
}
