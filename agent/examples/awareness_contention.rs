//! Resource-awareness contention check: drives a shipped Linux agent while a disposable VM is short of
//! CPU, memory or both, and fails when a warning is missed, late, duplicated or invented.
//!
//! Usage: cargo run --release --example awareness_contention -- pressure|growth [CYCLES] [AGENT_BINARY]
//!        cargo run --release --example awareness_contention -- here pressure|growth CYCLES AGENT_BINARY
//!
//! The first form boots a 2-CPU Linux VM whose memory and disk rate are capped, and stops it on exit or
//! after an hour. The same program, built for Linux, is the VM's init process. The second form exhausts
//! the memory of the Mac it runs on, so it refuses to start outside a disposable CI runner. A separate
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
const USAGE: &str = "usage: awareness_contention [here] pressure|growth [CYCLES] [AGENT_BINARY]";

#[derive(Clone, Copy, PartialEq)]
enum Profile {
    Pressure,
    Growth,
}

impl std::fmt::Display for Profile {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::Pressure => "pressure",
            Self::Growth => "growth",
        })
    }
}

fn parse_run(profile: &str, cycles: &str) -> Option<(Profile, usize)> {
    let profile = match profile {
        "pressure" => Profile::Pressure,
        "growth" => Profile::Growth,
        _ => return None,
    };
    Some((profile, cycles.parse().ok().filter(|cycles| *cycles > 0)?))
}

fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    if arguments.first().is_some_and(|argument| argument == "worker") {
        check::worker(&arguments[1..]);
    }
    #[cfg(target_os = "linux")]
    if std::process::id() == 1 {
        check::run_as_init();
    }
    #[cfg(target_os = "macos")]
    if arguments.first().is_some_and(|argument| argument == "here") {
        return check::run_here(&arguments[1..]);
    }
    match host(&arguments) {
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

fn host(arguments: &[String]) -> Result<bool, Box<dyn Error>> {
    let argument = |index: usize| arguments.get(index).map(String::as_str);
    let (profile, cycles) = parse_run(argument(0).unwrap_or_default(), argument(1).unwrap_or("5")).ok_or(USAGE)?;
    let memory = match profile {
        Profile::Pressure => "1024",
        Profile::Growth => "4096",
    };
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
    let agent_binary = fs::read(&agent).map_err(|error| format!("{}: {error}; build it with xsh tasks.xsh -- agent-build", agent.display()))?;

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
                    // Not println!: its panic would abort without stopping the VM.
                    writeln!(std::io::stdout(), "{result}")?;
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
    for directory in ["dev", "etc", "etc/ssl", "etc/ssl/certs", "modules", "proc", "root", "run", "sys", "usr", "usr/local", "usr/local/bin"] {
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

mod check {
    use super::{FAILED, MARK, PASSED, Profile, parse_run};
    use stats::awareness::model::{Operation, Owner, RegistrationInput, Request, Response, RuleKind, StatusSnapshot, Transition, WarningView};
    use stats::awareness::server::{ClientError, call, follow};
    use std::collections::HashSet;
    use std::fs::{self, File, OpenOptions};
    use std::io::{Read, Seek, SeekFrom, Write};
    use std::net::TcpListener;
    use std::os::fd::AsRawFd;
    use std::os::unix::fs::OpenOptionsExt;
    use std::os::unix::net::UnixStream;
    use std::path::{Path, PathBuf};
    use std::process::{Child, Command};
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::{Arc, Condvar, Mutex};
    use std::thread::{self, sleep};
    use std::time::Duration;

    #[cfg(target_os = "linux")]
    use linux as platform;
    #[cfg(target_os = "macos")]
    use macos as platform;

    /// The agent's `XDG_RUNTIME_DIR`, below the platform's scratch directory.
    const RUNTIME: &str = "awareness";
    /// A volume small enough to fill.
    const STATE: &str = "awareness/stats";
    const SOCKET: &str = "awareness/stats/awareness-v1.sock";
    const FILLER: &str = "awareness/stats/filler";
    const FIGURES: &str = "figures";
    const TOKEN: &str = "token";
    const CONFIG: &str = "agent.json";
    const RECEIPT_LIMIT: f64 = 5.0;
    const RECEIPT_TIMEOUT: f64 = 90.0;
    const RECOVERY_TIMEOUT: f64 = 150.0;
    /// The reference and the agent read a figure that moves every 2 s at different moments.
    const REFERENCE_SKEW: f64 = 0.5;
    /// Three one-minute windows of growth, plus the scans at either end.
    const GROWTH_RECEIPT: std::ops::RangeInclusive<f64> = 178.0..=200.0;
    const GROWTH_MIB_PER_MINUTE: u64 = 700;
    const GROWTH_MIB: u64 = 2940;
    const GROWTH_STEP_MIB: u64 = 8;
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
        unsafe { libc::clock_gettime(platform::CLOCK, &raw mut time) };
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

    fn scratch(name: &str) -> PathBuf {
        platform::scratch().join(name)
    }

    /// One look at the kernel's own figures.
    struct Reading {
        /// Named by `platform::FIGURES`.
        figures: [f64; 2],
        available_mib: f64,
        /// Whether they meet the documented critical rule.
        critical: bool,
    }

    /// Figures the reference process publishes in shared memory, as f64 bits.
    #[repr(C)]
    struct Figures {
        peaks: [AtomicU64; 2],
        low_mib: AtomicU64,
        /// When the figures first met the critical rule, or 0.
        crossed: AtomicU64,
        /// The share of samples since `crossed` that met the rule.
        critical_share: AtomicU64,
        /// `RESTART` until the reference process has started again, or `FINISH` to end it.
        request: AtomicU64,
    }

    const RESTART: u64 = 1;
    const FINISH: u64 = 2;

    impl Figures {
        fn open() -> &'static Self {
            let file = OpenOptions::new().read(true).write(true).create(true).truncate(false).open(scratch(FIGURES)).unwrap();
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
            self.request.store(RESTART, Ordering::SeqCst);
        }


        fn peaks(&self) -> String {
            let [first, second] = platform::FIGURES;
            format!("peak_{first}={:.2} peak_{second}={:.2} low_available_mib={:.0} critical_share={:.2}", load(&self.peaks[0]), load(&self.peaks[1]), load(&self.low_mib), load(&self.critical_share))
        }
    }

    fn load(cell: &AtomicU64) -> f64 {
        f64::from_bits(cell.load(Ordering::SeqCst))
    }

    fn time(cell: &AtomicU64) -> Option<f64> {
        Some(load(cell)).filter(|at| *at > 0.0)
    }

    fn store(cell: &AtomicU64, value: f64) {
        cell.store(value.to_bits(), Ordering::SeqCst);
    }

    pub fn worker(arguments: &[String]) -> ! {
        let number = |index: usize| arguments[index].parse::<u64>().unwrap();
        if arguments[0] == "reference" {
            reference();
        }
        platform::make_expendable();
        match arguments[0].as_str() {
            "exit" => std::process::exit(0),
            "spin" => loop {
                std::hint::spin_loop();
            },
            "churn" => loop {
                start("exit", 0).wait().unwrap();
            },
            "stream" => stream(),
            "grow" => {
                let mut blocks = Vec::new();
                for _ in 0..GROWTH_MIB / GROWTH_STEP_MIB {
                    blocks.push(vec![1_u8; GROWTH_STEP_MIB as usize * MIB]);
                    std::hint::black_box(&blocks);
                    sleep(Duration::from_millis(60_000 * GROWTH_STEP_MIB / GROWTH_MIB_PER_MINUTE));
                }
                pause_forever()
            }
            other => platform::worker(other, number(1)),
        }
    }

    fn start(worker: &str, argument: u64) -> Child {
        Command::new(std::env::current_exe().unwrap()).args(["worker", worker, &argument.to_string()]).spawn().unwrap()
    }

    /// Publishes the peak figures and when they met the critical rule.
    fn reference() -> ! {
        let figures = Figures::open();
        platform::raise_priority();
        let mut source = platform::Source::open();
        let (mut critical_samples, mut samples) = (0_u32, 0_u32);
        loop {
            let request = figures.request.load(Ordering::SeqCst);
            if request == FINISH {
                std::process::exit(0);
            }
            if request == RESTART {
                store(&figures.low_mib, f64::MAX);
                for cell in [&figures.peaks[0], &figures.peaks[1], &figures.crossed, &figures.critical_share] {
                    store(cell, 0.0);
                }
                (critical_samples, samples) = (0, 0);
                figures.request.store(0, Ordering::SeqCst);
            }
            let Reading { figures: latest, available_mib, critical } = source.read();
            for (peak, value) in figures.peaks.iter().zip(latest) {
                store(peak, load(peak).max(value));
            }
            store(&figures.low_mib, load(&figures.low_mib).min(available_mib));
            if critical && samples == 0 {
                store(&figures.crossed, now());
            }
            if critical || samples > 0 {
                samples += 1;
                critical_samples += u32::from(critical);
                store(&figures.critical_share, f64::from(critical_samples) / f64::from(samples));
            }
            sleep(Duration::from_millis(100));
        }
    }

    /// Reads the disk through the page cache, which stays reclaimable.
    fn stream() -> ! {
        let mut disk = File::open(platform::disk()).unwrap();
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
                let socket = scratch(SOCKET);
                loop {
                    let resume = after;
                    let _ = follow(Some(&socket), resume, |frame| {
                        let at = now();
                        let mut received = follower.received.lock().unwrap();
                        received.frames.push(at);
                        // A reconnection brings the events it missed, or after a gap the active warnings.
                        let missed = frame.warnings.iter().flatten().filter(|event| after.is_some_and(|seen| event.sequence > seen));
                        received.events.extend(missed.chain(&frame.event).map(|event| (at, event.clone())));
                        after = frame.cursor.or(after).max(frame.event.as_ref().map(|event| event.sequence));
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

        fn recovery(&self, start: usize) -> Option<f64> {
            self.wait(start, RuleKind::HostPressureCritical, &[Transition::Recovery], RECOVERY_TIMEOUT).map(|(at, _)| at)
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
                        Some(reply) => rows.push([((now() - begin) * 1000.0) as u64, reply.coverage.pressure_age_ms, reply.coverage.process_age_ms]),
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

    fn ask(request: &Request) -> Result<Response, ClientError> {
        call(Some(&scratch(SOCKET)), request)
    }

    fn status() -> Option<StatusSnapshot> {
        ask(&Request::new(Operation::Status)).ok()?.status
    }

    fn refreshed(resume_ms: u64, reply_ms: u64, pressure_ms: u64, process_age_ms: u64) -> bool {
        pressure_ms >= resume_ms && pressure_ms <= reply_ms
            && reply_ms.checked_sub(resume_ms).is_some_and(|elapsed| process_age_ms <= elapsed)
    }

    #[test]
    fn a_fresh_reply_needs_both_sources_after_resume() {
        assert!(refreshed(20_000, 22_010, 22_000, 2_010));
        assert!(!refreshed(20_000, 22_010, 19_999, 0));
        assert!(!refreshed(20_000, 22_010, 22_000, 2_011));
        assert!(!refreshed(20_000, 22_010, 22_011, 0));
        assert!(!refreshed(20_000, 22_010, 22_000, u64::MAX));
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

    fn write_private(path: &Path, text: &str) {
        OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path).unwrap().write_all(text.as_bytes()).unwrap();
    }

    fn start_agent(binary: &Path, port: u16) -> Child {
        let (config, token) = (scratch(CONFIG), scratch(TOKEN));
        write_private(&token, &format!("nft_{}", "0".repeat(43)));
        write_private(&config, &format!(r#"{{"endpoint":"http://127.0.0.1:{port}","hostId":"h_{}","tokenFile":"{}"}}"#, "0".repeat(32), token.display()));
        let agent = platform::agent(binary).arg("--config").arg(config).env_clear().env("XDG_RUNTIME_DIR", scratch(RUNTIME)).env("HOME", platform::scratch()).spawn().unwrap();
        let deadline = now() + 60.0;
        while status().is_none() {
            assert!(now() < deadline, "the agent did not start");
            sleep(Duration::from_millis(200));
        }
        agent
    }

    fn signal(agent: &Child, signal: libc::c_int) {
        // SAFETY: kill takes no pointer; the unreaped child keeps its PID.
        assert_eq!(unsafe { libc::kill(agent.id() as libc::pid_t, signal) }, 0);
    }

    fn fill_journal() {
        let mut filler = File::create(scratch(FILLER)).unwrap();
        while filler.write_all(&[0; PAGE]).is_ok() {}
    }

    struct Check {
        supervisor: Arc<Supervisor>,
        figures: &'static Figures,
        binary: PathBuf,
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

        /// The delay from critical pressure, as the reference saw it, to the warning.
        fn expect_in_time(&mut self, received: Option<f64>) -> Option<f64> {
            let latency = received.zip(time(&self.figures.crossed)).map(|(at, crossed)| at - crossed);
            self.expect(latency.is_some_and(|latency| (-REFERENCE_SKEW..RECEIPT_LIMIT).contains(&latency)), "no warning within 5 s of critical pressure");
            latency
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
                let mut stream = UnixStream::connect(scratch(SOCKET)).unwrap();
                stream.write_all(b"{\"version\":1,\"op\":\"follow\"}\n").unwrap();
                slow_subscriber = Some(stream);
            }
            let ages = Ages::start();
            for cycle in 0..cycles {
                let start = self.supervisor.count();
                self.figures.restart();
                let begin = now();
                let load = platform::exhaust_memory();
                let received = self.supervisor.critical(start).map(|(at, _)| at);
                // The stall figures keep rising after the first receipt; a short hold records how far.
                sleep(Duration::from_secs(5));
                drop(load);
                let latency = self.expect_in_time(received);
                let recovered = received.and_then(|_| self.supervisor.recovery(start));
                report!(
                    "episode profile={profile} cycle={cycle} missed={} latency_s={} crossed_after_s={} received_after_s={} recovered_after_s={} {} transitions={}",
                    received.is_none(),
                    seconds(latency),
                    seconds(time(&self.figures.crossed).map(|at| at - begin)),
                    seconds(received.map(|at| at - begin)),
                    seconds(recovered.map(|at| at - begin)),
                    self.figures.peaks(),
                    self.supervisor.transitions(start, begin),
                );
                self.expect(recovered.is_some(), "no recovery");
                sleep(Duration::from_secs(2));
            }
            ages.finish(profile);
            drop(background);
            drop(slow_subscriber);
            if everything {
                fs::remove_file(scratch(FILLER)).unwrap();
            }
            report!("agent after={profile} {}", platform::usage(&self.agent));
        }

        fn suspension(&mut self) {
            let start = self.supervisor.count();
            self.figures.restart();
            let load = platform::exhaust_memory();
            let opened = self.supervisor.critical(start).map(|(at, _)| at);
            signal(&self.agent, libc::SIGSTOP);
            let stopped = now();
            let answered = status().is_some();
            sleep(Duration::from_secs(20));
            let latency = self.expect_in_time(opened);
            let resume_ms = stats::awareness::platform::monotonic_ms().expect("collector clock");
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
            let stale = first.as_ref().map(|reply| reply.stale);
            let recovered = self.supervisor.recovery(start);
            report!("suspension latency_s={} answered_while_stopped={answered} frames_while_stopped={frames} first_status_after_s={after:.2} stale={stale:?} transitions={}", seconds(latency), self.supervisor.transitions(start, stopped));
            self.expect(!answered, "the stopped collector answered a status request");
            if let Some(reply) = first {
                report!("resume_ms={resume_ms} reply_ms={} pressure_ms={} process_age_ms={}", reply.mono_ms, reply.pressure.observed_mono_ms, reply.coverage.process_age_ms);
                // Both readers can finish before the first successful socket request.
                self.expect(reply.stale || refreshed(resume_ms, reply.mono_ms, reply.pressure.observed_mono_ms, reply.coverage.process_age_ms), "a resumed agent presented old samples as fresh");
            } else {
                self.expect(false, "no status after resume");
            }
            self.expect(recovered.is_some(), "no recovery after a suspension");
        }

        fn restart(&mut self) {
            let start = self.supervisor.count();
            self.figures.restart();
            let load = platform::exhaust_memory();
            let opened = self.supervisor.critical(start);
            sleep(Duration::from_secs(3));
            // A warning can arrive just before the independent sampler records the crossing.
            let latency = self.expect_in_time(opened.as_ref().map(|(at, _)| *at));
            self.agent.kill().unwrap();
            self.agent.wait().unwrap();
            let killed = now();
            sleep(Duration::from_secs(5));
            self.agent = start_agent(&self.binary, self.port);
            let blind = now() - killed;
            sleep(Duration::from_secs(10));
            let mut request = Request::new(Operation::Warnings);
            request.active = Some(true);
            let active: Vec<String> = ask(&request).unwrap().warnings.unwrap_or_default().into_iter().map(|warning| warning.id).collect();
            drop(load);
            let recovered = self.supervisor.recovery(start);
            report!("restart latency_s={} blind_s={blind:.2} active={active:?} transitions={}", seconds(latency), self.supervisor.transitions(start, killed));
            self.expect(opened.is_some_and(|(_, event)| active == [event.id]), "a restarted agent lost or duplicated the active warning");
            self.expect(recovered.is_some(), "no recovery after a restart");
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
            ask(&request).unwrap();
            let start_index = self.supervisor.count();
            let begin = now();
            let mut load = Pool(vec![start("grow", 0)]);
            let pid = load.0[0].id();
            let received = self.supervisor.wait(start_index, RuleKind::ProcessMemoryGrowth, &[Transition::Opening], *GROWTH_RECEIPT.end());
            let alive = load.0[0].try_wait().unwrap().is_none();
            let names = |warning: &WarningView| warning.subject.as_ref().is_some_and(|subject| subject.key.pid == pid);
            let mut request = Request::new(Operation::Warnings);
            request.pid = Some(own_pid);
            let owner_query = ask(&request).unwrap().warnings.unwrap_or_default().iter().any(names);
            let names_child = received.as_ref().is_some_and(|(_, warning)| names(warning));
            let names_owner = received.as_ref().is_some_and(|(_, warning)| warning.owner.as_ref() == Some(&owner));
            drop(load);
            drop(background);
            let ended = self.supervisor.wait(start_index, RuleKind::ProcessMemoryGrowth, &[Transition::Ended, Transition::Recovery], 180.0);
            let received_after = received.as_ref().map(|(at, _)| at - begin);
            report!(
                "growth cpu={cpu} received_after_s={} child_alive={alive} names_child={names_child} names_owner={names_owner} owner_query={owner_query} transitions={}",
                seconds(received_after),
                self.supervisor.transitions(start_index, begin),
            );
            self.expect(received_after.is_some_and(|after| GROWTH_RECEIPT.contains(&after)), "the growth warning did not come after three windows of growth");
            self.expect(alive && names_child && owner_query, "no growth warning for the child while it ran");
            self.expect(names_owner, "the growth warning does not name the registered owner");
            self.expect(ended.is_some(), "no end of the growth warning after the child exited");
        }
    }

    /// Runs one profile and says whether it passed.
    fn run(binary: PathBuf, profile: Profile, cycles: usize) -> bool {
        let figures = Figures::open();
        let _reference = platform::start_reference();
        let port = stalled_upload();
        let agent = start_agent(&binary, port);
        let mut check = Check { supervisor: Supervisor::start(), figures, binary, agent, port, failed: false };
        sleep(Duration::from_secs(5));
        report!("start profile={profile} {}", platform::usage(&check.agent));
        let induced = if profile == Profile::Pressure {
            check.healthy_load();
            check.pressure_episodes("memory", cycles, false, false);
            check.pressure_episodes("cpu-memory", cycles, true, false);
            check.pressure_episodes("combined", cycles, true, true);
            check.suspension();
            check.restart();
            3 * cycles + 2
        } else {
            check.growth(false);
            check.growth(true);
            2
        };
        let received = check.supervisor.received.lock().unwrap().events.clone();
        let ids: HashSet<&str> = received.iter().map(|(_, event)| event.id.as_str()).collect();
        let openings = received.iter().filter(|(_, event)| event.transition == Transition::Opening).count();
        report!("episodes induced={induced} reported={} openings={openings}", ids.len());
        check.expect(ids.len() == induced && openings == induced, "the induced episodes did not each open once");
        let running = check.agent.try_wait().unwrap().is_none();
        check.expect(running, "the agent died");
        if running {
            report!("agent after=all {}", platform::usage(&check.agent));
        }
        let _ = check.agent.kill();
        check.figures.request.store(FINISH, Ordering::SeqCst);
        println!("{MARK}{}", if check.failed { FAILED } else { PASSED });
        !check.failed
    }

    #[cfg(target_os = "linux")]
    pub fn run_as_init() -> ! {
        linux::prepare();
        // The kernel passes unknown name=value parameters to init as environment.
        let contention = std::env::var("contention").unwrap();
        let (profile, cycles) = contention.split_once(',').unwrap();
        let (profile, cycles) = parse_run(profile, cycles).unwrap();
        run(PathBuf::from("/usr/local/bin/stats"), profile, cycles);
        linux::power_off()
    }

    #[cfg(target_os = "macos")]
    pub fn run_here(arguments: &[String]) -> std::process::ExitCode {
        let Some(((profile, cycles), binary)) = (match arguments {
            [profile, cycles, binary] => parse_run(profile, cycles).zip(Some(binary)),
            _ => None,
        }) else {
            eprintln!("{}", super::USAGE);
            return std::process::ExitCode::from(2);
        };
        if std::env::var_os("GITHUB_ACTIONS").is_none() {
            eprintln!("awareness_contention: this exhausts the host's memory; run it only on a disposable CI runner");
            return std::process::ExitCode::from(2);
        }
        macos::prepare();
        let passed = run(fs::canonicalize(binary).unwrap(), profile, cycles);
        macos::clean_up();
        std::process::ExitCode::from(u8::from(!passed))
    }

    #[cfg(target_os = "linux")]
    mod linux {
        use super::*;
        use std::ffi::CString;
        use std::os::unix::fs::FileExt;

        pub const CLOCK: libc::clockid_t = libc::CLOCK_BOOTTIME;
        pub const FIGURES: [&str; 2] = ["some", "full"];
        const CRITICAL_FULL: f64 = 10.0;
        const CRITICAL_SOME: f64 = 20.0;
        const FREE_MIB: u64 = 140;
        const THRASH_MIB: usize = 260;
        const THRASHERS: usize = 24;
        const DISK: &str = "/dev/vda";

        pub fn scratch() -> &'static Path {
            Path::new("/run")
        }

        pub fn disk() -> PathBuf {
            PathBuf::from(DISK)
        }

        pub fn agent(binary: &Path) -> Command {
            Command::new(binary)
        }

        pub fn make_expendable() {
            fs::write("/proc/self/oom_score_adj", "1000").unwrap();
        }

        pub fn start_reference() -> Child {
            start("reference", 0)
        }

        pub fn raise_priority() {
            fs::write("/proc/self/oom_score_adj", "-1000").unwrap();
            // SAFETY: neither call takes a pointer.
            unsafe {
                assert_eq!(libc::mlockall(libc::MCL_CURRENT | libc::MCL_FUTURE), 0);
                assert_eq!(libc::setpriority(libc::PRIO_PROCESS, 0, -15), 0);
            }
        }

        fn kib_field(text: &str, name: &str) -> Option<u64> {
            text.lines().find_map(|line| line.strip_prefix(name))?.split_whitespace().next()?.parse().ok()
        }

        pub struct Source {
            pressure: File,
            memory: File,
            buffer: [u8; PAGE],
        }

        impl Source {
            pub fn open() -> Self {
                Self { pressure: File::open("/proc/pressure/memory").unwrap(), memory: File::open("/proc/meminfo").unwrap(), buffer: [0; PAGE] }
            }

            pub fn read(&mut self) -> Reading {
                let length = self.pressure.read_at(&mut self.buffer, 0).unwrap();
                let text = std::str::from_utf8(&self.buffer[..length]).unwrap();
                let average = |kind: &str| -> f64 { text.lines().find_map(|line| line.strip_prefix(kind)).unwrap().split_whitespace().next().unwrap().parse().unwrap() };
                let (some, full) = (average("some avg10="), average("full avg10="));
                let length = self.memory.read_at(&mut self.buffer, 0).unwrap();
                let text = std::str::from_utf8(&self.buffer[..length]).unwrap();
                let total = kib_field(text, "MemTotal:").unwrap() as f64;
                let available = kib_field(text, "MemAvailable:").unwrap() as f64;
                Reading { figures: [some, full], available_mib: available / 1024.0, critical: full >= CRITICAL_FULL || some >= CRITICAL_SOME && available < total / 5.0 }
            }
        }

        pub fn worker(name: &str, argument: u64) -> ! {
            match name {
                "thrash" => thrash(argument),
                "hold" => {
                    let block = vec![1_u8; argument as usize * MIB];
                    std::hint::black_box(&block);
                    pause_forever()
                }
                other => panic!("unknown worker: {other}"),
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

        /// Fills memory until only the pages the thrashers compete for remain.
        pub fn exhaust_memory() -> Pool {
            let available = Source::open().read().available_mib as u64;
            let mut pool = Pool(vec![start("hold", available.saturating_sub(FREE_MIB).max(16))]);
            pool.add(THRASHERS, "thrash");
            pool
        }

        pub fn usage(agent: &Child) -> String {
            let status = fs::read_to_string(format!("/proc/{}/status", agent.id())).unwrap();
            let stat = fs::read_to_string(format!("/proc/{}/stat", agent.id())).unwrap();
            let fields: Vec<&str> = stat.rsplit_once(')').unwrap().1.split_whitespace().collect();
            let ticks: u64 = fields[11].parse::<u64>().unwrap() + fields[12].parse::<u64>().unwrap();
            // SAFETY: sysconf takes no pointer.
            let rate = unsafe { libc::sysconf(libc::_SC_CLK_TCK) } as f64;
            let memory = |name| kib_field(&status, name).unwrap();
            let kills = kib_field(&fs::read_to_string("/proc/vmstat").unwrap(), "oom_kill ").unwrap();
            format!("available_mib={:.0} rss_kib={} peak_rss_kib={} cpu_s={:.2} oom_kills={kills}", Source::open().read().available_mib, memory("VmRSS:"), memory("VmHWM:"), ticks as f64 / rate)
        }

        fn mount(kind: &str, target: &Path, options: &str) {
            fs::create_dir_all(target).unwrap();
            let [kind, target, options] = [kind, target.to_str().unwrap(), options].map(|text| CString::new(text).unwrap());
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

        pub fn prepare() {
            mount("proc", Path::new("/proc"), "");
            mount("sysfs", Path::new("/sys"), "");
            mount("devtmpfs", Path::new("/dev"), "");
            mount("tmpfs", scratch(), "");
            load_modules();
            raise_loopback();
            mount("tmpfs", &super::scratch(STATE), "size=1m,mode=0700");
        }

        pub fn power_off() -> ! {
            // SAFETY: neither call takes a pointer.
            unsafe {
                libc::tcdrain(1);
                libc::reboot(libc::RB_POWER_OFF);
            }
            unreachable!("the VM is off")
        }
    }

    #[cfg(target_os = "macos")]
    mod macos {
        use super::*;
        use std::os::unix::fs::PermissionsExt;
        use std::sync::OnceLock;

        pub const CLOCK: libc::clockid_t = libc::CLOCK_MONOTONIC;
        pub const FIGURES: [&str; 2] = ["level", "compressor_mib"];
        const CRITICAL_LEVEL: u64 = 4;
        const HOLD_MIB: u64 = 512;

        pub fn scratch() -> &'static Path {
            static SCRATCH: OnceLock<PathBuf> = OnceLock::new();
            SCRATCH.get_or_init(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../.work/tmp/contention"))
        }

        pub fn disk() -> PathBuf {
            super::scratch("disk")
        }

        /// The LaunchAgent is interactive, so launchd limits it no more than this process.
        pub fn agent(binary: &Path) -> Command {
            Command::new(binary)
        }

        pub fn make_expendable() {}

        pub fn start_reference() -> Child {
            Command::new("sudo").args(["-n", "nice", "-n", "-15"]).arg(std::env::current_exe().unwrap()).args(["worker", "reference", "0"]).spawn().unwrap()
        }

        pub fn raise_priority() {}

        fn sysctl(name: &std::ffi::CStr) -> u64 {
            let mut value = 0_u64;
            let mut size = size_of::<u64>();
            // SAFETY: the name is NUL-terminated and the kernel writes at most size bytes; a four-byte
            // value leaves the upper half zero on these little-endian hosts.
            let result = unsafe { libc::sysctlbyname(name.as_ptr(), (&raw mut value).cast(), &raw mut size, std::ptr::null_mut(), 0) };
            assert_eq!(result, 0, "{name:?}");
            value
        }

        pub struct Source;

        impl Source {
            pub fn open() -> Self {
                Self
            }

            pub fn read(&mut self) -> Reading {
                let level = sysctl(c"kern.memorystatus_vm_pressure_level");
                Reading {
                    figures: [level as f64, sysctl(c"vm.compressor_bytes_used") as f64 / MIB as f64],
                    available_mib: sysctl(c"hw.memsize") as f64 / MIB as f64 * sysctl(c"kern.memorystatus_level") as f64 / 100.0,
                    critical: level >= CRITICAL_LEVEL,
                }
            }
        }

        pub fn worker(name: &str, argument: u64) -> ! {
            assert_eq!(name, "hold");
            let mut random = argument + 1;
            let mut block = vec![0_u64; HOLD_MIB as usize * MIB / size_of::<u64>()];
            loop {
                // Random contents do not compress, and rewriting them keeps every page in use.
                for word in &mut block {
                    random ^= random << 13;
                    random ^= random >> 7;
                    random ^= random << 17;
                    *word = random;
                }
                std::hint::black_box(&block);
            }
        }

        /// Keeps half as much memory again as the host has in use.
        pub fn exhaust_memory() -> Pool {
            let mut pool = Pool::default();
            pool.add((sysctl(c"hw.memsize") / MIB as u64 * 3 / 2 / HOLD_MIB) as usize, "hold");
            pool
        }

        /// What the agent reports about itself.
        pub fn usage(agent: &Child) -> String {
            let processes = ask(&Request::new(Operation::Ps)).ok().and_then(|response| response.processes).unwrap_or_default();
            processes.iter().find(|process| process.key.pid == agent.id()).map_or_else(
                || "agent=unobserved".to_owned(),
                |process| format!("footprint_kib={:?} peak_kib={:?} cpu_ms={:?}", process.footprint_bytes.map(|bytes| bytes / 1024), process.peak_bytes.map(|bytes| bytes / 1024), process.cpu_time_ns.map(|time| time / 1_000_000)),
            )
        }

        fn run_tool(command: &mut Command) {
            assert!(command.status().unwrap().success(), "{command:?}");
        }

        pub fn prepare() {
            fs::create_dir_all(super::scratch(STATE)).unwrap();
            File::create(disk()).unwrap().set_len(1 << 30).unwrap();
            let image = super::scratch("state.dmg");
            run_tool(Command::new("hdiutil").args(["create", "-quiet", "-size", "1m", "-fs", "HFS+", "-volname", "awareness"]).arg(&image));
            run_tool(Command::new("hdiutil").args(["attach", "-quiet", "-nobrowse", "-owners", "on", "-mountpoint"]).arg(super::scratch(STATE)).arg(&image));
            fs::set_permissions(super::scratch(STATE), fs::Permissions::from_mode(0o700)).unwrap();
        }

        pub fn clean_up() {
            run_tool(Command::new("hdiutil").args(["detach", "-quiet", "-force"]).arg(super::scratch(STATE)));
        }
    }
}
