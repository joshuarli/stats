use super::host::HostCache;
use super::model::*;
use super::platform::{PlatformSource, Source};
use super::store::{self, CHECKPOINT_FILE_NAME};
use super::tracker::{RuleSettings, Tracker};
use crate::runtime::Stop;
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{RecvTimeoutError, SyncSender, sync_channel};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

pub const PRESSURE_INTERVAL: Duration = Duration::from_millis(2_000);
pub const PROCESS_INTERVAL: Duration = Duration::from_millis(2_000);
const MAX_REQUEST_BYTES: usize = 16_384;
const MAX_RESPONSE_BYTES: usize = 1_048_576;
const MAX_PS_PROCESSES: usize = 512;
const SUBSCRIBER_CAPACITY: usize = 32;
const MAX_CONNECTIONS: usize = 64;
const MAX_FOLLOWERS: usize = 24;
const REQUEST_DEADLINE: Duration = Duration::from_secs(2);
const RESPONSE_DEADLINE: Duration = Duration::from_secs(5);
/// Stays below the client's response timeout, so a stuck reader is reported rather than timed out.
const FRESH_SCAN_DEADLINE: Duration = Duration::from_secs(3);
const MAX_SCAN_WAITERS: usize = 32;
const BUSY: &str = "awareness server is busy; retry";
const HEARTBEAT_INTERVAL: Duration = Duration::from_secs(5);
/// A follower treats a longer silence as a stopped collector; it spans several missed heartbeats.
const FOLLOW_SILENCE_LIMIT: Duration = Duration::from_secs(30);
const LINKS_CHECKPOINT_INTERVAL: Duration = Duration::from_secs(30);
const CHECKPOINT_RETRY_LIMIT: Duration = Duration::from_secs(30);

/// Names the socket of a collector that serves every local user. Its directory must already exist.
const SHARED_SOCKET_VARIABLE: &str = "STATS_AWARENESS_SOCKET";
/// Where clients look for a collector that runs as a system service.
const SHARED_SOCKET: &str = "/run/stats/awareness-v1.sock";

struct Subscriber {
    id: u64,
    sender: SyncSender<WarningView>,
}

struct State {
    tracker: Tracker,
    subscribers: Vec<Subscriber>,
    next_subscriber: u64,
}

impl State {
    fn new(tracker: Tracker) -> Self {
        Self { tracker, subscribers: Vec::new(), next_subscriber: 1 }
    }

    fn publish(&mut self, events: &[WarningView]) {
        if events.is_empty() {
            return;
        }
        let before = self.subscribers.len();
        self.subscribers.retain(|subscriber| events.iter().all(|event| subscriber.sender.try_send(event.clone()).is_ok()));
        self.tracker.note_subscribers_dropped((before - self.subscribers.len()) as u64);
    }
}

/// Counts process scans; one is running while `started` exceeds `finished`.
#[derive(Default)]
struct ScanProgress {
    started: u64,
    finished: u64,
    succeeded: bool,
    waiting: usize,
}

/// Who may connect, and what they may read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Access {
    /// Only the collector's own user, who reads everything.
    OwnUser,
    /// Every local user. Each reads host-wide state and its own processes; root and the collector's user read everything.
    AllUsers,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Viewer {
    Everything,
    User(u32),
}

impl Viewer {
    fn admit(access: Access, peer_uid: u32) -> Option<Self> {
        // SAFETY: geteuid takes no arguments and always succeeds.
        let own_uid = unsafe { libc::geteuid() };
        match access {
            _ if peer_uid == own_uid => Some(Self::Everything),
            Access::OwnUser => None,
            Access::AllUsers if peer_uid == 0 => Some(Self::Everything),
            Access::AllUsers => Some(Self::User(peer_uid)),
        }
    }

    /// An unknown user matches only a viewer who sees everything.
    fn sees_user(self, uid: Option<u32>) -> bool {
        match self {
            Self::Everything => true,
            Self::User(own) => uid == Some(own),
        }
    }

    /// A process is shown to its own user and to the user whose session it runs under.
    fn sees_process(self, process: &ProcessView) -> bool {
        self.sees_user(Some(process.uid)) || self.sees_user(process.owner_uid)
    }

    /// Whether to show the warning; hides another user's session labels in one that is shown.
    fn admit_warning(self, warning: &mut WarningView) -> bool {
        let Some(subject) = &mut warning.subject else { return true };
        if self.sees_user(subject.owner_uid) {
            return true;
        }
        if warning.rule == RuleKind::ActiveAfterCompletion {
            return false;
        }
        subject.owner = None;
        warning.owner = None;
        self.sees_user(subject.uid)
    }

    fn redact(self, response: &mut Response) {
        if let Some(status) = &mut response.status {
            status.active_warnings.retain_mut(|warning| self.admit_warning(warning));
            status.recent_events.retain_mut(|warning| self.admit_warning(warning));
        }
        if let Some(warnings) = &mut response.warnings {
            warnings.retain_mut(|warning| self.admit_warning(warning));
        }
        for process in response.processes.iter_mut().flatten() {
            if !self.sees_user(process.owner_uid) {
                process.owner = None;
                process.signals.retain(|signal| signal.kind == SignalKind::SustainedCpu);
            }
        }
        response.registration.take_if(|registration| !self.sees_user(registration.uid));
    }
}

struct Shared {
    access: Access,
    state: Mutex<State>,
    scans: Mutex<ScanProgress>,
    scan_finished: Condvar,
    host: HostCache,
    active_connections: AtomicUsize,
    heartbeat_interval: Duration,
}

impl Shared {
    fn new(tracker: Tracker, heartbeat_interval: Duration, access: Access) -> Self {
        Self { access, state: Mutex::new(State::new(tracker)), scans: Mutex::new(ScanProgress::default()), scan_finished: Condvar::new(), host: HostCache::default(), active_connections: AtomicUsize::new(0), heartbeat_interval }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().expect("awareness state lock poisoned")
    }

    /// Applies one observation and queues its events under a single lock, so a new follower's
    /// snapshot and its live events neither overlap nor leave a hole.
    fn observe(&self, observation: impl FnOnce(&mut Tracker) -> Vec<WarningView>) {
        let mut state = self.lock();
        let events = observation(&mut state.tracker);
        state.publish(&events);
    }

    fn scan_progress(&self) -> MutexGuard<'_, ScanProgress> {
        self.scans.lock().expect("awareness scan lock poisoned")
    }

    /// Returns once a scan that began after this call has been applied. Scans never overlap, and
    /// concurrent callers share one.
    fn fresh_scan(&self, source: &dyn Source) -> Result<(), &'static str> {
        const FAILED: &str = "process identities are unavailable";
        let deadline = Instant::now() + FRESH_SCAN_DEADLINE;
        let mut progress = self.scan_progress();
        let wanted = progress.started + 1;
        if progress.started != progress.finished {
            if progress.waiting >= MAX_SCAN_WAITERS {
                return Err(BUSY);
            }
            progress.waiting += 1;
            let limit = deadline.saturating_duration_since(Instant::now());
            let (woken, _) = self
                .scan_finished
                .wait_timeout_while(progress, limit, |progress| progress.started != progress.finished && progress.finished < wanted)
                .expect("awareness scan lock poisoned");
            progress = woken;
            progress.waiting -= 1;
            if progress.finished >= wanted {
                return if progress.succeeded { Ok(()) } else { Err(FAILED) };
            }
            if progress.started != progress.finished {
                return Err("process scan did not finish in time; retry");
            }
        }
        if self.run_scan(progress, source) { Ok(()) } else { Err(FAILED) }
    }

    /// The periodic scan; skipped while a requested one is running.
    fn scheduled_scan(&self, source: &dyn Source) {
        let progress = self.scan_progress();
        if progress.started == progress.finished {
            self.run_scan(progress, source);
        }
    }

    fn run_scan(&self, mut progress: MutexGuard<'_, ScanProgress>, source: &dyn Source) -> bool {
        progress.started += 1;
        drop(progress);
        let scan = source.scan_processes();
        match &scan {
            Some(scan) => self.observe(|tracker| tracker.observe_processes(scan)),
            None => {
                let now = source.monotonic_ms().unwrap_or(0);
                self.observe(|tracker| tracker.note_process_failure(now));
            }
        }
        let mut progress = self.scan_progress();
        progress.finished = progress.started;
        progress.succeeded = scan.is_some();
        self.scan_finished.notify_all();
        scan.is_some()
    }
}

fn checkpoint_loop(shared: Arc<Shared>, path: PathBuf, stop: &'static Stop) {
    let mut written: Option<(u64, u64)> = None;
    let mut links_written_at = Instant::now();
    let mut failures = 0u32;
    let mut retry_at = Instant::now();
    loop {
        let running = stop.sleep(Duration::from_millis(150));
        let candidate = {
            let state = shared.lock();
            let current = (state.tracker.revision(), state.tracker.links_revision());
            let due = match written {
                None => true,
                Some((revision, _)) if revision != current.0 => true,
                Some((_, links)) => links != current.1 && (!running || links_written_at.elapsed() >= LINKS_CHECKPOINT_INTERVAL),
            };
            (due && (!running || Instant::now() >= retry_at)).then(|| (current, state.tracker.checkpoint()))
        };
        if let Some((current, checkpoint)) = candidate {
            match store::save(&path, checkpoint) {
                Ok(()) => {
                    written = Some(current);
                    links_written_at = Instant::now();
                    failures = 0;
                }
                Err(error) => {
                    if failures == 0 {
                        crate::diagnostics::line(format_args!("stats: awareness checkpoint write failed: {}", error.kind()));
                    }
                    failures = failures.saturating_add(1);
                    retry_at = Instant::now() + Duration::from_secs(1 << failures.min(5)).min(CHECKPOINT_RETRY_LIMIT);
                }
            }
        }
        if !running {
            break;
        }
    }
}

pub struct ServiceHandle {
    threads: Vec<JoinHandle<()>>,
}

impl ServiceHandle {
    pub fn finish(self) {
        for thread in self.threads {
            let name = thread.thread().name().unwrap_or("stats-awareness").to_owned();
            if thread.join().is_err() {
                crate::diagnostics::line(format_args!("stats: {name} thread panicked"));
            }
        }
    }
}

pub fn default_socket_path() -> Option<PathBuf> {
    if let Some(runtime) = std::env::var_os("XDG_RUNTIME_DIR").filter(|value| Path::new(value).is_absolute()) {
        return Some(PathBuf::from(runtime).join("stats").join("awareness-v1.sock"));
    }
    let home = std::env::var_os("HOME").filter(|value| !value.is_empty())?;
    Some(PathBuf::from(home).join(".local/state/stats/awareness-v1.sock"))
}

fn ensure_socket_dir(path: &Path, access: Access) -> std::io::Result<()> {
    let Some(dir) = path.parent() else {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "socket path has no parent"));
    };
    if access == Access::OwnUser {
        let mut builder = fs::DirBuilder::new();
        builder.recursive(true).mode(0o700);
        builder.create(dir)?;
    }
    let metadata = fs::symlink_metadata(dir)?;
    // SAFETY: geteuid takes no arguments and always succeeds.
    if !metadata.is_dir() || metadata.uid() != unsafe { libc::geteuid() } {
        return Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, "awareness socket directory is not owned by this user"));
    }
    match access {
        Access::OwnUser => fs::set_permissions(dir, fs::Permissions::from_mode(0o700)),
        Access::AllUsers if metadata.mode() & 0o022 != 0 => Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, "awareness socket directory is writable by other users")),
        Access::AllUsers => Ok(()),
    }
}

fn bind_listener(path: &Path, access: Access) -> std::io::Result<UnixListener> {
    ensure_socket_dir(path, access)?;
    if let Ok(metadata) = fs::symlink_metadata(path) {
        if metadata.file_type().is_socket() {
            if UnixStream::connect(path).is_ok() {
                return Err(std::io::Error::new(std::io::ErrorKind::AddrInUse, "another awareness server is listening"));
            }
            let _ = fs::remove_file(path);
        } else {
            return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, "awareness socket path is not a socket"));
        }
    }
    let listener = UnixListener::bind(path)?;
    let mode = match access {
        Access::OwnUser => 0o600,
        Access::AllUsers => 0o666,
    };
    fs::set_permissions(path, fs::Permissions::from_mode(mode))?;
    Ok(listener)
}

pub struct ServiceOptions {
    pub socket_path: PathBuf,
    pub access: Access,
    pub settings: RuleSettings,
    pub pressure_interval: Duration,
    pub process_interval: Duration,
    pub heartbeat_interval: Duration,
    pub source: Arc<dyn Source>,
}

impl Default for ServiceOptions {
    fn default() -> Self {
        Self {
            socket_path: default_socket_path().unwrap_or_else(|| PathBuf::from("stats-awareness-v1.sock")),
            access: Access::OwnUser,
            settings: RuleSettings::default(),
            pressure_interval: PRESSURE_INTERVAL,
            process_interval: PROCESS_INTERVAL,
            heartbeat_interval: HEARTBEAT_INTERVAL,
            source: Arc::new(PlatformSource),
        }
    }
}

pub fn start(host_id: Option<String>, stop: &'static Stop) -> Option<ServiceHandle> {
    let shared_path = std::env::var_os(SHARED_SOCKET_VARIABLE).map(PathBuf::from).filter(|path| path.is_absolute());
    let (socket_path, access) = match shared_path {
        Some(path) => (path, Access::AllUsers),
        None => (default_socket_path()?, Access::OwnUser),
    };
    let options = ServiceOptions { socket_path, access, ..ServiceOptions::default() };
    match start_service(options, host_id, stop) {
        Ok(handle) => Some(handle),
        Err(error) => {
            crate::diagnostics::line(format_args!("stats: local awareness server unavailable: {error}"));
            None
        }
    }
}

pub fn start_service(options: ServiceOptions, host_id: Option<String>, stop: &'static Stop) -> std::io::Result<ServiceHandle> {
    let boot_id = options.source.boot_identity();
    let listener = bind_listener(&options.socket_path, options.access)?;
    listener.set_nonblocking(true)?;
    let bound_metadata = fs::metadata(&options.socket_path)?;
    let bound_identity = (bound_metadata.dev(), bound_metadata.ino());
    let checkpoint_path = options.socket_path.parent().unwrap_or_else(|| Path::new(".")).join(CHECKPOINT_FILE_NAME);
    let mut tracker = Tracker::new(options.settings.clone(), boot_id.clone(), host_id);
    if let Some(checkpoint) = store::load(&checkpoint_path, boot_id.as_deref()) {
        tracker.restore_checkpoint(checkpoint);
    }
    tracker.begin_journal_at(options.source.wall_ms().unwrap_or(1));
    let shared = Arc::new(Shared::new(tracker, options.heartbeat_interval, options.access));
    let mut threads = Vec::with_capacity(4);

    {
        let shared = Arc::clone(&shared);
        let interval = options.pressure_interval;
        let source = Arc::clone(&options.source);
        threads.push(thread::Builder::new().name("stats-awareness-pressure".to_owned()).spawn(move || pressure_loop(shared, interval, stop, source))?);
    }
    {
        let shared = Arc::clone(&shared);
        let interval = options.process_interval;
        let source = Arc::clone(&options.source);
        threads.push(thread::Builder::new().name("stats-awareness-process".to_owned()).spawn(move || process_loop(shared, interval, stop, source))?);
    }
    {
        let shared = Arc::clone(&shared);
        let source = Arc::clone(&options.source);
        let path = options.socket_path.clone();
        threads.push(thread::Builder::new().name("stats-awareness-server".to_owned()).spawn(move || server_loop(listener, shared, stop, source, path, bound_identity))?);
    }
    {
        let shared = Arc::clone(&shared);
        threads.push(thread::Builder::new().name("stats-awareness-checkpoint".to_owned()).spawn(move || checkpoint_loop(shared, checkpoint_path, stop))?);
    }
    Ok(ServiceHandle { threads })
}

fn note_missed_ticks(shared: &Shared, missed: u64) {
    if missed == 0 {
        return;
    }
    let mut state = shared.lock();
    for _ in 0..missed.min(1000) {
        state.tracker.note_skipped_tick();
    }
}

fn schedule_next(shared: &Shared, scheduled: &mut Instant, interval: Duration) -> Instant {
    *scheduled += interval;
    let now = Instant::now();
    if *scheduled < now {
        let interval_nanos = interval.as_nanos().max(1);
        let missed = (now.duration_since(*scheduled).as_nanos() / interval_nanos) as u64;
        note_missed_ticks(shared, missed);
        *scheduled = now + interval;
    }
    *scheduled
}

fn pressure_loop(shared: Arc<Shared>, interval: Duration, stop: &'static Stop, source: Arc<dyn Source>) {
    let mut scheduled = Instant::now();
    loop {
        let reading = source.read_pressure();
        shared.observe(|tracker| match reading {
            Some(reading) => tracker.observe_pressure(reading),
            None => tracker.note_pressure_failure(source.monotonic_ms().unwrap_or(0)),
        });
        let next = schedule_next(&shared, &mut scheduled, interval);
        if !stop.sleep(next.saturating_duration_since(Instant::now())) {
            break;
        }
    }
}

fn process_loop(shared: Arc<Shared>, interval: Duration, stop: &'static Stop, source: Arc<dyn Source>) {
    let mut scheduled = Instant::now();
    loop {
        shared.scheduled_scan(source.as_ref());
        let next = schedule_next(&shared, &mut scheduled, interval);
        if !stop.sleep(next.saturating_duration_since(Instant::now())) {
            break;
        }
    }
}

/// One of the `MAX_CONNECTIONS` slots, returned even when its client thread panics or never starts.
struct ConnectionSlot(Arc<Shared>);

impl ConnectionSlot {
    fn take(shared: &Arc<Shared>) -> Option<Self> {
        let taken = shared.active_connections.try_update(Ordering::SeqCst, Ordering::SeqCst, |active| (active < MAX_CONNECTIONS).then_some(active + 1));
        taken.is_ok().then(|| Self(Arc::clone(shared)))
    }
}

impl Drop for ConnectionSlot {
    fn drop(&mut self) {
        self.0.active_connections.fetch_sub(1, Ordering::SeqCst);
    }
}

fn server_loop(listener: UnixListener, shared: Arc<Shared>, stop: &'static Stop, source: Arc<dyn Source>, path: PathBuf, bound_identity: (u64, u64)) {
    while !stop.requested() {
        match listener.accept() {
            Ok((stream, _)) => {
                let Some(slot) = ConnectionSlot::take(&shared) else {
                    refuse_busy(&stream);
                    continue;
                };
                let source = Arc::clone(&source);
                // A failed spawn drops the closure, which closes the stream and returns the slot.
                let _ = thread::Builder::new().name("stats-awareness-client".to_owned()).spawn(move || handle_connection(stream, &slot.0, stop, source.as_ref()));
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                stop.wait_readable(&listener);
            }
            Err(_) => {
                if !stop.sleep(Duration::from_millis(250)) {
                    break;
                }
            }
        }
    }
    if let Ok(metadata) = fs::symlink_metadata(&path) {
        if (metadata.dev(), metadata.ino()) == bound_identity {
            let _ = fs::remove_file(&path);
        }
    }
}

fn refuse_busy(mut stream: &UnixStream) {
    if stream.set_nonblocking(true).is_ok() {
        if let Ok(mut text) = deser_json::to_string(&Response::error(BUSY)) {
            text.push('\n');
            let _ = stream.write_all(text.as_bytes());
        }
    }
}

/// Bounds a whole message, not each read or write, so a peer that trickles bytes cannot hold a slot.
struct DeadlineStream<'a> {
    stream: &'a UnixStream,
    deadline: Instant,
}

impl<'a> DeadlineStream<'a> {
    fn new(stream: &'a UnixStream, limit: Duration) -> Self {
        Self { stream, deadline: Instant::now() + limit }
    }

    fn remaining(&self) -> std::io::Result<Duration> {
        self.deadline
            .checked_duration_since(Instant::now())
            .filter(|remaining| !remaining.is_zero())
            .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::TimedOut, "message deadline expired"))
    }
}

impl Read for DeadlineStream<'_> {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        self.stream.set_read_timeout(Some(self.remaining()?))?;
        self.stream.read(buffer)
    }
}

impl Write for DeadlineStream<'_> {
    fn write(&mut self, buffer: &[u8]) -> std::io::Result<usize> {
        self.stream.set_write_timeout(Some(self.remaining()?))?;
        self.stream.write(buffer)
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

fn peer_credentials(stream: &UnixStream) -> Option<(u32, Option<u32>)> {
    let fd = stream.as_raw_fd();
    #[cfg(target_os = "macos")]
    {
        let mut uid: libc::uid_t = 0;
        let mut gid: libc::gid_t = 0;
        // SAFETY: getpeereid fills the two provided out-pointers for a live connected Unix socket.
        if unsafe { libc::getpeereid(fd, &mut uid, &mut gid) } != 0 {
            return None;
        }
        let mut pid: libc::pid_t = 0;
        let mut len = std::mem::size_of::<libc::pid_t>() as libc::socklen_t;
        // SAFETY: getsockopt receives a valid buffer and length for LOCAL_PEERPID on a live socket.
        let ok = unsafe { libc::getsockopt(fd, libc::SOL_LOCAL, libc::LOCAL_PEERPID, (&mut pid as *mut libc::pid_t).cast(), &mut len) } == 0;
        Some((uid, ok.then_some(pid.max(0) as u32)))
    }
    #[cfg(target_os = "linux")]
    {
        #[repr(C)]
        struct Ucred {
            pid: i32,
            uid: u32,
            gid: u32,
        }
        let mut cred = Ucred { pid: 0, uid: u32::MAX, gid: 0 };
        let mut len = std::mem::size_of::<Ucred>() as libc::socklen_t;
        // SAFETY: getsockopt receives a valid ucred buffer and length for SO_PEERCRED on a live socket.
        let ok = unsafe { libc::getsockopt(fd, libc::SOL_SOCKET, libc::SO_PEERCRED, (&mut cred as *mut Ucred).cast(), &mut len) } == 0;
        (ok && cred.pid > 0).then_some((cred.uid, Some(cred.pid as u32)))
    }
}

fn read_line_bounded<R: BufRead>(reader: &mut R, limit: usize) -> std::io::Result<Option<String>> {
    let mut bytes = Vec::new();
    loop {
        let available = reader.fill_buf()?;
        if available.is_empty() {
            if bytes.is_empty() {
                return Ok(None);
            }
            break;
        }
        let remaining = limit.saturating_sub(bytes.len());
        let take = available.len().min(remaining.saturating_add(1));
        let newline = available[..take].iter().position(|byte| *byte == b'\n');
        let length = newline.map(|index| index + 1).unwrap_or(take);
        bytes.extend_from_slice(&available[..length]);
        reader.consume(length);
        if bytes.len() > limit {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "message exceeds limit"));
        }
        if newline.is_some() {
            break;
        }
        if take == 0 {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidData, "message exceeds limit"));
        }
    }
    String::from_utf8(bytes).map(Some).map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "message is not UTF-8"))
}

fn write_response(stream: &UnixStream, response: &Response) -> std::io::Result<()> {
    let mut text = deser_json::to_string(response).map_err(std::io::Error::other)?;
    if text.len() > MAX_RESPONSE_BYTES {
        text = deser_json::to_string(&Response::error("response exceeds message limit")).map_err(std::io::Error::other)?;
    }
    text.push('\n');
    DeadlineStream::new(stream, RESPONSE_DEADLINE).write_all(text.as_bytes())
}

fn validate_owner(owner: &Option<Owner>) -> Result<(), &'static str> {
    let Some(owner) = owner else { return Ok(()) };
    let fields = [&owner.run_id, &owner.agent, &owner.repo, &owner.worktree, &owner.branch, &owner.campaign, &owner.session, &owner.parent, &owner.lane, &owner.coordinator];
    for field in fields.into_iter().flatten() {
        if field.len() > MAX_LABEL_BYTES || field.chars().any(char::is_control) {
            return Err("label is oversized or contains control characters");
        }
    }
    Ok(())
}

fn handle_connection(stream: UnixStream, shared: &Shared, stop: &'static Stop, source: &dyn Source) {
    if stream.set_nonblocking(false).is_err() {
        return;
    }
    let Some((peer_uid, peer_pid)) = peer_credentials(&stream) else {
        let _ = write_response(&stream, &Response::error("peer credentials unavailable"));
        return;
    };
    let Some(viewer) = Viewer::admit(shared.access, peer_uid) else {
        let _ = write_response(&stream, &Response::error("access denied"));
        return;
    };
    let line = match read_line_bounded(&mut BufReader::new(DeadlineStream::new(&stream, REQUEST_DEADLINE)), MAX_REQUEST_BYTES) {
        Ok(Some(line)) => line,
        Ok(None) => return,
        Err(error) => {
            let _ = write_response(&stream, &Response::error(format!("{error}")));
            return;
        }
    };
    let request: Request = match deser_json::from_str(line.trim()) {
        Ok(request) => request,
        Err(_) => {
            let _ = write_response(&stream, &Response::error("invalid request"));
            return;
        }
    };
    if request.version != PROTOCOL_VERSION {
        let _ = write_response(&stream, &Response::error("unsupported protocol version"));
        return;
    }
    if request.op == Operation::Follow {
        handle_follow(stream, shared, stop, source, request, viewer);
        return;
    }
    let mut response = handle_request(shared, source, &request, viewer, peer_uid, peer_pid);
    viewer.redact(&mut response);
    let _ = write_response(&stream, &response);
}

fn handle_request(shared: &Shared, source: &dyn Source, request: &Request, viewer: Viewer, peer_uid: u32, peer_pid: Option<u32>) -> Response {
    if request.op == Operation::Host {
        return match shared.host.read(source) {
            Ok(host) => Response { host: Some(host), ..Response::ok() },
            Err(error) => Response::error(error),
        };
    }
    // Authority over a root is decided from a scan taken after the request arrived.
    if matches!(request.op, Operation::Register | Operation::Unregister) {
        if let Err(error) = shared.fresh_scan(source) {
            return Response::error(error);
        }
    }
    let now_mono = source.monotonic_ms().unwrap_or(0);
    let now_wall = source.wall_ms().unwrap_or(0);
    let mut state = shared.lock();
    match request.op {
        Operation::Status => {
            let mut response = Response::ok();
            response.status = Some(state.tracker.status(now_mono, now_wall));
            response
        }
        Operation::Ps => {
            let mut processes = state.tracker.processes(now_mono);
            processes.retain(|process| viewer.sees_process(process));
            processes.truncate(MAX_PS_PROCESSES);
            let mut response = Response::ok();
            response.coverage = Some(state.tracker.coverage(now_mono));
            response.processes = Some(processes);
            response
        }
        Operation::Warnings => {
            let recipient = match request.pid.map(|pid| state.tracker.explain(pid, now_mono).filter(|process| viewer.sees_process(process)).map(|process| process.key)) {
                Some(None) => return Response::error("pid is not currently observed"),
                Some(key) => key,
                None => None,
            };
            let mut response = Response::ok();
            response.cursor = Some(state.tracker.cursor());
            response.stale = Some(state.tracker.evidence_stale(now_mono));
            response.registration = recipient.and_then(|key| state.tracker.owning_registration(key)).cloned();
            if let Some(after) = request.after {
                replay(&state.tracker, after, recipient, now_mono, &mut response);
            } else if request.active.unwrap_or(true) {
                response.warnings = Some(active_warnings(&state.tracker, recipient, now_mono));
            } else {
                response.warnings = Some(state.tracker.journal(recipient));
            }
            response
        }
        Operation::Explain => {
            let Some(pid) = request.pid else { return Response::error("pid is required") };
            match state.tracker.explain(pid, now_mono).filter(|process| viewer.sees_process(process)) {
                Some(view) => {
                    let mut response = Response::ok();
                    response.processes = Some(vec![view]);
                    response
                }
                None => Response::error("pid is not currently observed"),
            }
        }
        Operation::Register => {
            let Some(input) = request.registration.as_ref() else { return Response::error("registration is required") };
            if let Err(error) = validate_owner(&input.owner) {
                return Response::error(error);
            }
            let Some(view) = state.tracker.explain(input.pid, now_mono) else {
                return Response::error("pid is not currently observed");
            };
            if view.uid != peer_uid {
                return Response::error("pid is not owned by the peer user");
            }
            if input.start.is_some_and(|start| start != view.key.start) {
                return Response::error("pid identity does not match");
            }
            if !peer_pid.is_some_and(|peer| state.tracker.is_rooted_at(peer, view.key)) {
                return Response::error("peer is not rooted at pid");
            }
            let result = match request.workload.clone() {
                Some(workload) => state.tracker.report_workload(view.key, input.owner.clone(), workload, now_mono, now_wall),
                None => state.tracker.register(view.key, input.owner.clone(), now_mono, now_wall),
            };
            match result {
                Ok(registration) => {
                    let mut response = Response::ok();
                    response.registration = Some(registration);
                    response
                }
                Err(error) => Response::error(error),
            }
        }
        Operation::Unregister => {
            let Some(pid) = request.pid else { return Response::error("pid is required") };
            let start = request.registration.as_ref().and_then(|registration| registration.start);
            let Some(registration) = state.tracker.registration(pid, start).filter(|registration| viewer.sees_user(registration.uid)) else {
                return Response::error("registration not found");
            };
            if !peer_pid.is_some_and(|peer| state.tracker.is_rooted_at(peer, registration.root)) {
                return Response::error("peer is not rooted at pid");
            }
            let removed = state.tracker.unregister(pid, start);
            if removed { Response::ok() } else { Response::error("registration not found") }
        }
        Operation::Follow | Operation::Host => Response::error("operation is not served here"),
    }
}

fn peer_closed(stream: &UnixStream) -> bool {
    let fd = stream.as_raw_fd();
    let mut byte = 0u8;
    // SAFETY: recv reads at most one byte into a valid buffer on a live socket with MSG_PEEK not consuming data.
    let result = unsafe { libc::recv(fd, (&mut byte as *mut u8).cast(), 1, libc::MSG_PEEK | libc::MSG_DONTWAIT) };
    if result == 0 {
        return true;
    }
    if result > 0 {
        return true;
    }
    let error = std::io::Error::last_os_error();
    !matches!(error.kind(), std::io::ErrorKind::WouldBlock)
}

fn active_warnings(tracker: &Tracker, recipient: Option<ProcessKey>, now_mono: u64) -> Vec<WarningView> {
    match recipient {
        Some(key) => tracker.warnings_for(key, now_mono),
        None => tracker.active_warnings(now_mono),
    }
}

fn replay(tracker: &Tracker, after: u64, recipient: Option<ProcessKey>, now_mono: u64, response: &mut Response) {
    match tracker.events_after(after, recipient) {
        Ok(events) => response.warnings = Some(events),
        Err(oldest) => {
            response.warnings = Some(active_warnings(tracker, recipient, now_mono));
            response.gap_from_sequence = Some(oldest);
        }
    }
}

fn follow_frame(tracker: &Tracker, now_mono: u64) -> Response {
    let mut response = Response::ok();
    response.coverage = Some(tracker.coverage(now_mono));
    response.cursor = Some(tracker.cursor());
    response.stale = Some(tracker.evidence_stale(now_mono));
    response
}

fn handle_follow(stream: UnixStream, shared: &Shared, stop: &'static Stop, source: &dyn Source, request: Request, viewer: Viewer) {
    let now = || source.monotonic_ms().unwrap_or(0);
    let (subscriber_id, receiver, initial) = {
        let mut state = shared.lock();
        if state.subscribers.len() >= MAX_FOLLOWERS {
            drop(state);
            let _ = write_response(&stream, &Response::error(BUSY));
            return;
        }
        let (sender, receiver) = sync_channel::<WarningView>(SUBSCRIBER_CAPACITY);
        let id = state.next_subscriber;
        state.next_subscriber = state.next_subscriber.saturating_add(1);
        state.subscribers.push(Subscriber { id, sender });
        let now_mono = now();
        let mut response = follow_frame(&state.tracker, now_mono);
        match request.after {
            Some(after) => replay(&state.tracker, after, None, now_mono, &mut response),
            None => response.warnings = Some(state.tracker.active_warnings(now_mono)),
        }
        (id, receiver, response)
    };
    let mut next = Some(initial);
    let mut heartbeat_due = Instant::now() + shared.heartbeat_interval;
    while !stop.requested() {
        if let Some(mut frame) = next.take() {
            viewer.redact(&mut frame);
            if write_response(&stream, &frame).is_err() {
                break;
            }
        }
        match receiver.recv_timeout(heartbeat_due.saturating_duration_since(Instant::now()).min(Duration::from_secs(1))) {
            Ok(mut event) => {
                if !viewer.admit_warning(&mut event) {
                    continue;
                }
                let mut response = Response::ok();
                response.event = Some(event);
                next = Some(response);
            }
            Err(RecvTimeoutError::Timeout) => {
                if peer_closed(&stream) {
                    break;
                }
                if Instant::now() >= heartbeat_due {
                    let mut frame = follow_frame(&shared.lock().tracker, now());
                    // An event queued since the timeout is newer than anything the follower has read.
                    frame.cursor = None;
                    next = Some(frame);
                    heartbeat_due = Instant::now() + shared.heartbeat_interval;
                }
            }
            Err(RecvTimeoutError::Disconnected) => {
                let frame = {
                    let state = shared.lock();
                    let now_mono = now();
                    let mut frame = follow_frame(&state.tracker, now_mono);
                    frame.warnings = Some(state.tracker.active_warnings(now_mono));
                    frame.gap_from_sequence = frame.cursor;
                    viewer.redact(&mut frame);
                    frame
                };
                let _ = write_response(&stream, &frame);
                break;
            }
        }
    }
    remove_subscriber(shared, subscriber_id);
}

fn remove_subscriber(shared: &Shared, id: u64) {
    let mut state = shared.lock();
    state.subscribers.retain(|subscriber| subscriber.id != id);
}

fn request(stream: &mut UnixStream, request: &Request) -> std::io::Result<String> {
    let mut text = deser_json::to_string(request).map_err(std::io::Error::other)?;
    text.push('\n');
    stream.write_all(text.as_bytes())?;
    stream.flush()?;
    let reader_stream = stream.try_clone()?;
    let mut reader = BufReader::new(reader_stream);
    read_line_bounded(&mut reader, MAX_RESPONSE_BYTES)?.ok_or_else(|| std::io::Error::new(std::io::ErrorKind::UnexpectedEof, "server closed without a response"))
}

#[derive(Debug)]
pub struct ClientError(String);

impl ClientError {
    pub fn new(message: impl Into<String>) -> Self {
        Self(message.into())
    }
}

impl std::fmt::Display for ClientError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

impl std::error::Error for ClientError {}

impl From<std::io::Error> for ClientError {
    fn from(error: std::io::Error) -> Self {
        Self(error.to_string())
    }
}

pub fn connect(path: Option<&Path>) -> Result<UnixStream, ClientError> {
    let Some(own) = path.map(Path::to_path_buf).or_else(default_socket_path) else {
        return Err(ClientError::new("HOME is not set"));
    };
    UnixStream::connect(&own)
        .or_else(|error| match error.kind() {
            // A killed collector leaves its socket file behind, so existence does not show that one answers.
            std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused if path.is_none() => UnixStream::connect(SHARED_SOCKET).map_err(|_| error),
            _ => Err(error),
        })
        .map_err(|error| ClientError::new(format!("awareness service is unavailable at {}: {error}", own.display())))
}

pub fn call(path: Option<&Path>, request_value: &Request) -> Result<Response, ClientError> {
    let mut stream = connect(path)?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let line = request(&mut stream, request_value)?;
    let response: Response = deser_json::from_str(line.trim()).map_err(|error| ClientError::new(format!("invalid server response: {error}")))?;
    if !response.ok {
        return Err(ClientError::new(response.error.unwrap_or_else(|| "server rejected request".to_owned())));
    }
    Ok(response)
}

/// Streams frames until `on_frame` returns false. A closed, silent or refusing server is an error,
/// so a follower never mistakes a stopped collector for a healthy one.
pub fn follow<F>(path: Option<&Path>, after: Option<u64>, mut on_frame: F) -> Result<(), ClientError>
where
    F: FnMut(&Response) -> bool,
{
    let mut stream = connect(path)?;
    stream.set_read_timeout(Some(FOLLOW_SILENCE_LIMIT))?;
    stream.set_write_timeout(Some(RESPONSE_DEADLINE))?;
    let mut request = Request::new(Operation::Follow);
    request.after = after;
    let mut text = deser_json::to_string(&request).map_err(|error| ClientError::new(error.to_string()))?;
    text.push('\n');
    stream.write_all(text.as_bytes())?;
    let mut reader = BufReader::new(stream);
    loop {
        let line = match read_line_bounded(&mut reader, MAX_RESPONSE_BYTES) {
            Ok(Some(line)) => line,
            Ok(None) => return Err(ClientError::new("awareness service closed the stream")),
            Err(error) if matches!(error.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {
                return Err(ClientError::new("awareness service stopped sending heartbeats"));
            }
            Err(error) => return Err(error.into()),
        };
        let response: Response = deser_json::from_str(line.trim()).map_err(|error| ClientError::new(format!("invalid server response: {error}")))?;
        if !response.ok {
            return Err(ClientError::new(response.error.unwrap_or_else(|| "server rejected request".to_owned())));
        }
        if !on_frame(&response) {
            return Ok(());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::awareness::host::HostReading;
    use crate::awareness::platform::{self, PressureReading};
    use std::sync::atomic::{AtomicBool, AtomicU64};

    struct FakeSource {
        pressure: Mutex<Option<PressureReading>>,
        processes: Mutex<Vec<ProcessSnapshot>>,
        scans_fail: AtomicBool,
        scans_block: AtomicBool,
        host_reads: AtomicU64,
        host_blocks: AtomicBool,
        /// Zero for the real clock.
        frozen_ms: AtomicU64,
    }

    impl FakeSource {
        fn new(pressure: PressureReading, processes: Vec<ProcessSnapshot>) -> Self {
            Self { pressure: Mutex::new(Some(pressure)), processes: Mutex::new(processes), scans_fail: AtomicBool::new(false), scans_block: AtomicBool::new(false), host_reads: AtomicU64::new(0), host_blocks: AtomicBool::new(false), frozen_ms: AtomicU64::new(0) }
        }

        fn set_pressure(&self, level: PressureLevel) {
            let mut guard = self.pressure.lock().unwrap();
            if let Some(reading) = guard.as_mut() {
                reading.level = level;
            }
        }
    }

    impl Source for FakeSource {
        fn monotonic_ms(&self) -> Option<u64> {
            match self.frozen_ms.load(Ordering::SeqCst) {
                0 => platform::monotonic_ms(),
                frozen => Some(frozen),
            }
        }

        fn wall_ms(&self) -> Option<u64> {
            platform::wall_ms()
        }

        fn boot_identity(&self) -> Option<String> {
            Some("test-boot".to_owned())
        }

        fn read_pressure(&self) -> Option<PressureReading> {
            let mut guard = self.pressure.lock().unwrap();
            let reading = guard.as_mut()?;
            reading.mono_ms = platform::monotonic_ms()?;
            reading.wall_ms = platform::wall_ms()?;
            Some(reading.clone())
        }

        fn scan_processes(&self) -> Option<ProcessScan> {
            while self.scans_block.load(Ordering::SeqCst) {
                thread::sleep(Duration::from_millis(5));
            }
            if self.scans_fail.load(Ordering::SeqCst) {
                return None;
            }
            let processes = self.processes.lock().unwrap().clone();
            Some(ProcessScan {
                mono_ms: platform::monotonic_ms()?,
                wall_ms: platform::wall_ms()?,
                listed: processes.len() as u32,
                denied: 0,
                elapsed_ms: 0,
                processes,
                complete: true,
            })
        }

        fn read_host(&self) -> Option<HostReading> {
            let reads = self.host_reads.fetch_add(1, Ordering::SeqCst) + 1;
            while self.host_blocks.load(Ordering::SeqCst) {
                thread::sleep(Duration::from_millis(5));
            }
            Some(HostReading { mono_ms: self.monotonic_ms()?, wall_ms: reads, ..HostReading::default() })
        }
    }

    fn pressure(level: PressureLevel) -> PressureReading {
        PressureReading {
            mono_ms: 0,
            wall_ms: 0,
            level,
            total_bytes: 16 * 1024 * 1024 * 1024,
            available_bytes: Some(8 * 1024 * 1024 * 1024),
            swap_in_bytes: Some(0),
            swap_out_bytes: Some(0),
        }
    }

    fn process(pid: u32, ppid: u32, start: u64, uid: u32, memory: u64) -> ProcessSnapshot {
        ProcessSnapshot {
            pid,
            ppid,
            pgid: pid,
            uid,
            start,
            name: format!("p{pid}"),
            footprint_bytes: Some(memory),
            resident_bytes: Some(memory),
            peak_bytes: None,
            cpu_time_ns: Some(0),
            disk_read_bytes: None,
            disk_write_bytes: None,
        }
    }

    fn test_settings() -> RuleSettings {
        let mut settings = RuleSettings::test();
        settings.pressure_recovery_ms = 120;
        settings.stale_after_ms = 500;
        settings.gap_reset_ms = 400;
        settings
    }

    struct TestServer {
        socket: PathBuf,
        dir: PathBuf,
        stop: &'static Stop,
        source: Arc<FakeSource>,
        handle: Option<ServiceHandle>,
    }

    impl TestServer {
        fn start(pressure: PressureReading, processes: Vec<ProcessSnapshot>) -> Self {
            Self::start_with(test_settings(), pressure, processes)
        }

        fn start_with(settings: RuleSettings, pressure: PressureReading, processes: Vec<ProcessSnapshot>) -> Self {
            static COUNTER: AtomicU64 = AtomicU64::new(1);
            let unique = format!("stats-awareness-test-{}-{}", std::process::id(), COUNTER.fetch_add(1, Ordering::SeqCst));
            let dir = std::env::temp_dir().join(&unique);
            let socket = dir.join("awareness.sock");
            let source = Arc::new(FakeSource::new(pressure, processes));
            let options = ServiceOptions {
                socket_path: socket.clone(),
                access: Access::OwnUser,
                settings,
                pressure_interval: Duration::from_millis(15),
                process_interval: Duration::from_millis(15),
                heartbeat_interval: Duration::from_millis(50),
                source: source.clone(),
            };
            let stop: &'static Stop = Box::leak(Box::new(Stop::new().unwrap()));
            let handle = start_service(options, Some("host-test".to_owned()), stop).unwrap();
            Self { socket, dir, stop, source, handle: Some(handle) }
        }

        fn call(&self, request: Request) -> Result<Response, ClientError> {
            call(Some(&self.socket), &request)
        }
    }

    impl Drop for TestServer {
        fn drop(&mut self) {
            self.stop.request();
            if let Some(handle) = self.handle.take() {
                handle.finish();
            }
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    fn wait_until<F: FnMut() -> bool>(mut check: F, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if check() {
                return true;
            }
            thread::sleep(Duration::from_millis(10));
        }
        check()
    }

    #[test]
    fn service_serves_status_registration_explain_and_warnings_across_restartable_follow() {
        let pid = std::process::id();
        let child_pid = pid + 1;
        // SAFETY: geteuid takes no arguments and always succeeds.
        let uid = unsafe { libc::geteuid() };
        let server = TestServer::start(pressure(PressureLevel::Normal), vec![process(pid, 1, 100, uid, 10_000_000), process(child_pid, pid, 200, uid, 20_000_000)]);

        let ready = wait_until(|| {
            let Ok(response) = server.call(Request::new(Operation::Status)) else { return false };
            let status = response.status.unwrap();
            status.coverage.processes_observed == 2 && status.pressure.level == PressureLevel::Normal
        }, Duration::from_secs(2));
        assert!(ready, "service never observed fake processes");

        let metadata = fs::metadata(&server.socket).unwrap();
        assert_eq!(metadata.mode() & 0o777, 0o600);
        let dir_metadata = fs::metadata(server.dir.clone()).unwrap();
        assert_eq!(dir_metadata.mode() & 0o777, 0o700);

        let status = server.call(Request::new(Operation::Status)).unwrap().status.unwrap();
        assert_eq!(status.version, PROTOCOL_VERSION);
        assert_eq!(status.boot_id.as_deref(), Some("test-boot"));
        assert_eq!(status.host_id.as_deref(), Some("host-test"));
        assert!(!status.pressure.stale);
        assert_eq!(status.coverage.processes_listed, 2);
        assert!(status.recent_events.is_empty());

        let mut register = Request::new(Operation::Register);
        register.registration = Some(RegistrationInput {
            pid,
            start: Some(100),
            owner: Some(Owner { run_id: Some("run-1".to_owned()), agent: Some("worker".to_owned()), repo: Some("stats".to_owned()), worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }),
        });
        register.workload = Some(Workload { state: WorkloadState::Running, timeout_seconds: Some(120), output_bytes: Some(0) });
        let registration = server.call(register.clone()).unwrap().registration.unwrap();
        assert_eq!(registration.workload, register.workload);
        register.workload.as_mut().unwrap().timeout_seconds = Some(240);
        assert!(server.call(register).unwrap_err().to_string().contains("invalid workload transition"));
        assert_eq!(registration.root, ProcessKey { pid, start: 100 });
        assert_eq!(registration.owner.unwrap().run_id.as_deref(), Some("run-1"));

        let ps = server.call(Request::new(Operation::Ps)).unwrap().processes.unwrap();
        let child = ps.iter().find(|view| view.key.pid == child_pid).unwrap();
        assert_eq!(child.attribution, Attribution::VerifiedDescendant);
        assert_eq!(child.owner.as_ref().unwrap().run_id.as_deref(), Some("run-1"));

        let mut explain = Request::new(Operation::Explain);
        explain.pid = Some(child_pid);
        let explained = server.call(explain).unwrap().processes.unwrap().pop().unwrap();
        assert_eq!(explained.key, ProcessKey { pid: child_pid, start: 200 });
        assert_eq!(explained.owner.unwrap().agent.as_deref(), Some("worker"));

        let mut wrong_start = Request::new(Operation::Register);
        wrong_start.registration = Some(RegistrationInput { pid, start: Some(101), owner: None });
        assert!(server.call(wrong_start).unwrap_err().to_string().contains("pid identity does not match"));

        let mut spoofed_root = Request::new(Operation::Register);
        spoofed_root.registration = Some(RegistrationInput { pid: child_pid, start: Some(200), owner: None });
        assert!(server.call(spoofed_root).unwrap_err().to_string().contains("not rooted at pid"));

        let mut oversized = Request::new(Operation::Register);
        oversized.registration = Some(RegistrationInput {
            pid,
            start: Some(100),
            owner: Some(Owner { run_id: Some("x".repeat(MAX_LABEL_BYTES + 1)), agent: None, repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }),
        });
        assert!(server.call(oversized).unwrap_err().to_string().contains("oversized"));

        let mut control = Request::new(Operation::Register);
        control.registration = Some(RegistrationInput {
            pid,
            start: Some(100),
            owner: Some(Owner { run_id: Some("bad\nlabel".to_owned()), agent: None, repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }),
        });
        assert!(server.call(control).unwrap_err().to_string().contains("control"));

        server.source.set_pressure(PressureLevel::Critical);
        let open = wait_until(|| {
            let Ok(response) = server.call(Request::new(Operation::Warnings)) else { return false };
            response.warnings.as_ref().is_some_and(|warnings| warnings.iter().any(|warning| warning.rule == RuleKind::HostPressureCritical && warning.transition == Transition::Opening))
        }, Duration::from_secs(2));
        assert!(open, "critical pressure did not open a warning");
        let warning = server.call(Request::new(Operation::Warnings)).unwrap().warnings.unwrap().pop().unwrap();
        assert_eq!(warning.severity, Severity::Critical);
        assert_eq!(warning.owner, None);
        let opening_sequence = warning.sequence;

        let (sender, receiver) = std::sync::mpsc::channel::<Response>();
        let socket = server.socket.clone();
        let follower = thread::spawn(move || {
            follow(Some(&socket), Some(opening_sequence), |response| {
                let _ = sender.send(response.clone());
                true
            })
        });
        let initial = receiver.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(initial.event.is_none());

        server.source.set_pressure(PressureLevel::Normal);
        let recovery = wait_until(|| {
            let Ok(Some(response)) = receiver.recv_timeout(Duration::from_millis(50)).map(Some).or_else(|error| match error {
                std::sync::mpsc::RecvTimeoutError::Timeout => Ok(None),
                std::sync::mpsc::RecvTimeoutError::Disconnected => Err(error),
            }) else {
                return false;
            };
            response.event.as_ref().is_some_and(|event| event.transition == Transition::Recovery)
        }, Duration::from_secs(1));
        assert!(recovery, "follow never received recovery event");

        server.stop.request();
        let ended = follower.join().unwrap().unwrap_err();
        assert!(ended.to_string().contains("closed"), "a stopped collector looked like a normal end: {ended}");
        let state = server.source.pressure.lock().unwrap().clone().unwrap();
        assert_eq!(state.level, PressureLevel::Normal);
        assert!(wait_until(|| !server.socket.exists(), Duration::from_secs(1)));
    }

    #[test]
    fn restart_on_the_same_boot_reconciles_active_warning_and_registration_without_duplicate_opening() {
        static COUNTER: AtomicU64 = AtomicU64::new(100);
        let unique = format!("stats-restart-{}-{}", std::process::id(), COUNTER.fetch_add(1, Ordering::SeqCst));
        let dir = std::env::temp_dir().join(&unique);
        let socket = dir.join("awareness.sock");
        let pid = std::process::id();
        let child_pid = pid + 1;
        // SAFETY: geteuid takes no arguments and always succeeds.
        let uid = unsafe { libc::geteuid() };
        let processes = || vec![process(pid, 1, 100, uid, 10_000_000), process(child_pid, pid, 200, uid, 20_000_000)];
        let mut settings = test_settings();
        settings.pressure_recovery_ms = 250;

        let stop_first: &'static Stop = Box::leak(Box::new(Stop::new().unwrap()));
        let first_source = Arc::new(FakeSource::new(pressure(PressureLevel::Critical), processes()));
        let first_options = ServiceOptions { socket_path: socket.clone(), access: Access::OwnUser, settings: settings.clone(), pressure_interval: Duration::from_millis(15), process_interval: Duration::from_millis(15), heartbeat_interval: Duration::from_millis(50), source: first_source };
        let first = start_service(first_options, Some("host-test".to_owned()), stop_first).unwrap();
        assert!(wait_until(|| {
            let Ok(response) = call(Some(&socket), &Request::new(Operation::Status)) else { return false };
            let status = response.status.unwrap();
            status.coverage.processes_observed == 2 && status.active_warnings.iter().any(|warning| warning.rule == RuleKind::HostPressureCritical)
        }, Duration::from_secs(2)));
        let mut register = Request::new(Operation::Register);
        register.registration = Some(RegistrationInput {
            pid,
            start: Some(100),
            owner: Some(Owner { run_id: Some("run-restart".to_owned()), agent: Some("worker".to_owned()), repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }),
        });
        call(Some(&socket), &register).unwrap();
        let opening = call(Some(&socket), &Request::new(Operation::Warnings)).unwrap().warnings.unwrap().pop().unwrap();
        assert_eq!(opening.rule, RuleKind::HostPressureCritical);
        stop_first.request();
        first.finish();
        assert!(!socket.exists());
        let state_path = dir.join(CHECKPOINT_FILE_NAME);
        let saved = store::load(&state_path, Some("test-boot")).expect("checkpoint saved on graceful stop");
        assert!(saved.active.iter().any(|warning| warning.id == opening.id));
        assert!(saved.registrations.iter().any(|registration| registration.root == ProcessKey { pid, start: 100 }));

        let stop_second: &'static Stop = Box::leak(Box::new(Stop::new().unwrap()));
        let second_source = Arc::new(FakeSource::new(pressure(PressureLevel::Normal), processes()));
        let second_options = ServiceOptions { socket_path: socket.clone(), access: Access::OwnUser, settings, pressure_interval: Duration::from_millis(15), process_interval: Duration::from_millis(15), heartbeat_interval: Duration::from_millis(50), source: second_source };
        let second = start_service(second_options, Some("host-test".to_owned()), stop_second).unwrap();
        assert!(wait_until(|| {
            let Ok(response) = call(Some(&socket), &Request::new(Operation::Ps)) else { return false };
            let processes = response.processes.unwrap_or_default();
            processes.iter().any(|view| view.key.pid == child_pid && view.attribution == Attribution::VerifiedDescendant && view.owner.as_ref().and_then(|owner| owner.run_id.as_deref()) == Some("run-restart"))
        }, Duration::from_secs(2)), "restored registration did not attribute the child after restart");

        let mut all = Request::new(Operation::Warnings);
        all.active = Some(false);
        assert!(wait_until(|| {
            let Ok(response) = call(Some(&socket), &all) else { return false };
            response.warnings.unwrap_or_default().iter().any(|warning| warning.id == opening.id && warning.transition == Transition::Recovery)
        }, Duration::from_secs(2)), "restored active critical warning never recovered after sustained normal pressure");
        let events = call(Some(&socket), &all).unwrap().warnings.unwrap();
        assert_eq!(events.iter().filter(|warning| warning.id == opening.id && warning.transition == Transition::Opening).count(), 1);
        assert_eq!(events.iter().filter(|warning| warning.id == opening.id && warning.transition == Transition::Recovery).count(), 1);
        assert!(events.windows(2).all(|pair| pair[0].sequence < pair[1].sequence));

        stop_second.request();
        second.finish();
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn malformed_and_oversized_requests_are_rejected_without_crashing_the_service() {
        // SAFETY: geteuid takes no arguments and always succeeds.
        let uid = unsafe { libc::geteuid() };
        let server = TestServer::start(pressure(PressureLevel::Normal), vec![process(std::process::id(), 1, 100, uid, 1024)]);
        assert!(wait_until(|| server.call(Request::new(Operation::Status)).is_ok(), Duration::from_secs(2)));

        let mut raw = UnixStream::connect(&server.socket).unwrap();
        let _ = raw.set_read_timeout(Some(Duration::from_secs(1)));
        raw.write_all(b"not json\n").unwrap();
        let mut buffer = [0u8; 512];
        let read = raw.read(&mut buffer).unwrap();
        assert!(String::from_utf8_lossy(&buffer[..read]).contains("invalid request"));

        let mut wrong_version = UnixStream::connect(&server.socket).unwrap();
        let _ = wrong_version.set_read_timeout(Some(Duration::from_secs(1)));
        wrong_version.write_all(b"{\"version\":999,\"op\":\"status\"}\n").unwrap();
        let read = wrong_version.read(&mut buffer).unwrap();
        assert!(String::from_utf8_lossy(&buffer[..read]).contains("unsupported protocol version"));

        let mut oversized = UnixStream::connect(&server.socket).unwrap();
        let _ = oversized.set_read_timeout(Some(Duration::from_secs(1)));
        let _ = oversized.set_write_timeout(Some(Duration::from_secs(1)));
        let payload = vec![b' '; MAX_REQUEST_BYTES + 1024];
        let _ = oversized.write_all(&payload);
        let _ = oversized.shutdown(std::net::Shutdown::Write);
        let read = oversized.read(&mut buffer).unwrap_or(0);
        if read > 0 {
            assert!(String::from_utf8_lossy(&buffer[..read]).contains("message exceeds limit"));
        }

        assert!(server.call(Request::new(Operation::Status)).is_ok());
    }

    #[test]
    fn slow_subscriber_is_dropped_with_dropped_coverage_and_listener_stays_responsive() {
        let shared = Arc::new(Shared::new(Tracker::new(test_settings(), Some("boot".to_owned()), Some("host".to_owned())), HEARTBEAT_INTERVAL, Access::OwnUser));
        let (sender, receiver) = sync_channel::<WarningView>(1);
        {
            let mut state = shared.lock();
            state.subscribers.push(Subscriber { id: 1, sender });
        }
        let opening = {
            let mut state = shared.lock();
            let events = state.tracker.observe_pressure(pressure(PressureLevel::Critical));
            state.publish(&events);
            events
        };
        assert_eq!(opening.len(), 1);
        let lost = {
            let mut state = shared.lock();
            let events = state.tracker.note_pressure_failure(3_000);
            state.publish(&events);
            events
        };
        assert_eq!(lost.len(), 1);
        let state = shared.lock();
        assert!(state.subscribers.is_empty());
        assert_eq!(state.tracker.coverage(3_000).subscriber_dropped, 1);
        drop(state);
        let first = receiver.try_recv().unwrap();
        assert_eq!(first.transition, Transition::Opening);
        assert!(matches!(receiver.try_recv(), Err(std::sync::mpsc::TryRecvError::Disconnected)));
    }

    #[test]
    fn follower_heartbeats_report_a_stalled_reader_before_any_warning_exists() {
        let server = TestServer::start(pressure(PressureLevel::Normal), vec![process(std::process::id(), 1, 100, 0, 1024)]);
        assert!(wait_until(|| server.call(Request::new(Operation::Status)).is_ok_and(|response| response.status.unwrap().coverage.processes_observed == 1), Duration::from_secs(2)));
        let mut seen_current = false;
        let result = follow(Some(&server.socket), None, |frame| {
            match frame.stale {
                Some(false) if !seen_current => {
                    seen_current = true;
                    server.source.scans_fail.store(true, Ordering::SeqCst);
                    true
                }
                Some(true) => false,
                _ => true,
            }
        });
        assert!(result.is_ok());
        assert!(seen_current);
    }

    #[test]
    fn a_cursor_from_another_journal_gets_a_gap_and_the_active_snapshot() {
        let server = TestServer::start(pressure(PressureLevel::Critical), Vec::new());
        assert!(wait_until(|| server.call(Request::new(Operation::Warnings)).is_ok_and(|response| !response.warnings.unwrap().is_empty()), Duration::from_secs(2)));
        for foreign in [3, u64::MAX] {
            let mut first = None;
            follow(Some(&server.socket), Some(foreign), |frame| {
                first = Some(frame.clone());
                false
            })
            .unwrap();
            let first = first.unwrap();
            assert!(first.gap_from_sequence.is_some());
            assert_eq!(first.warnings.unwrap().len(), 1);
            let mut resumed = None;
            follow(Some(&server.socket), first.cursor, |frame| {
                resumed = Some(frame.clone());
                false
            })
            .unwrap();
            assert_eq!(resumed.unwrap().gap_from_sequence, None);
        }
    }

    #[test]
    fn a_stuck_process_scan_fails_registrations_in_bounded_time_and_leaves_status_available() {
        let pid = std::process::id();
        // SAFETY: geteuid takes no arguments and always succeeds.
        let uid = unsafe { libc::geteuid() };
        let server = TestServer::start(pressure(PressureLevel::Normal), vec![process(pid, 1, 100, uid, 1_000)]);
        let register = || {
            let mut request = Request::new(Operation::Register);
            request.registration = Some(RegistrationInput { pid, start: None, owner: None });
            server.call(request).map(|_| ()).map_err(|error| error.to_string())
        };
        server.source.scans_block.store(true, Ordering::SeqCst);
        thread::sleep(Duration::from_millis(50));
        let refusals = thread::scope(|scope| {
            let calls: Vec<_> = (0..40).map(|_| scope.spawn(register)).collect();
            thread::sleep(Duration::from_millis(500));
            assert!(server.call(Request::new(Operation::Status)).is_ok());
            calls.into_iter().map(|call| call.join().unwrap().unwrap_err()).collect::<Vec<_>>()
        });
        assert_eq!(refusals.iter().filter(|error| error.contains("did not finish in time")).count(), MAX_SCAN_WAITERS);
        assert_eq!(refusals.iter().filter(|error| error.contains(BUSY)).count(), 40 - MAX_SCAN_WAITERS);
        server.source.scans_block.store(false, Ordering::SeqCst);
        assert_eq!(register(), Ok(()));
    }

    #[test]
    fn critical_pressure_reaches_a_follower_while_scans_journal_checkpoints_and_other_clients_are_blocked() {
        let settings = RuleSettings { journal_capacity: 4, ..test_settings() };
        let server = TestServer::start_with(settings, pressure(PressureLevel::Normal), Vec::new());
        let status = || server.call(Request::new(Operation::Status)).unwrap().status.unwrap();
        let blocked_followers: Vec<_> = (0..MAX_FOLLOWERS - 1)
            .map(|_| {
                let mut stream = UnixStream::connect(&server.socket).unwrap();
                stream.write_all(b"{\"version\":1,\"op\":\"follow\"}\n").unwrap();
                stream
            })
            .collect();
        let checkpoint = server.dir.join(crate::awareness::store::CHECKPOINT_FILE_NAME);
        let blocked = wait_until(
            || {
                let _ = fs::remove_file(&checkpoint);
                fs::create_dir(&checkpoint).is_ok()
            },
            Duration::from_secs(2),
        );
        assert!(blocked);
        for _ in 0..3 {
            server.source.set_pressure(PressureLevel::Critical);
            assert!(wait_until(|| !status().active_warnings.is_empty(), Duration::from_secs(5)));
            server.source.set_pressure(PressureLevel::Normal);
            assert!(wait_until(|| status().active_warnings.is_empty(), Duration::from_secs(5)));
        }
        assert_eq!(status().coverage.journal_dropped, 2);

        server.source.scans_block.store(true, Ordering::SeqCst);
        thread::scope(|scope| {
            for _ in 0..MAX_SCAN_WAITERS {
                scope.spawn(|| {
                    let mut request = Request::new(Operation::Register);
                    request.registration = Some(RegistrationInput { pid: std::process::id(), start: None, owner: None });
                    server.call(request)
                });
            }
            thread::sleep(Duration::from_millis(200));
            let mut raised = None;
            let mut received = None;
            let followed = follow(Some(&server.socket), None, |frame| {
                let Some(raised_at) = raised else {
                    raised = Some(Instant::now());
                    server.source.set_pressure(PressureLevel::Critical);
                    return true;
                };
                received = frame.event.as_ref().map(|event| (event.rule, event.transition));
                received.is_none() && Instant::now() < raised_at + Duration::from_secs(5)
            });
            server.source.scans_block.store(false, Ordering::SeqCst);
            assert!(followed.is_ok());
            assert_eq!(received, Some((RuleKind::HostPressureCritical, Transition::Opening)));
        });
        assert!(checkpoint.is_dir());
        drop(blocked_followers);
    }

    #[test]
    fn host_readings_are_shared_and_a_stuck_read_holds_one_connection() {
        let server = TestServer::start(pressure(PressureLevel::Normal), Vec::new());
        let read = || server.call(Request::new(Operation::Host)).map(|response| response.host.unwrap()).map_err(|error| error.to_string());
        thread::sleep(Duration::from_millis(100));
        assert_eq!(server.source.host_reads.load(Ordering::SeqCst), 0, "nothing reads the host until a viewer asks");
        let now = platform::monotonic_ms().unwrap();
        server.source.frozen_ms.store(now, Ordering::SeqCst);

        server.source.host_blocks.store(true, Ordering::SeqCst);
        thread::scope(|scope| {
            let first = scope.spawn(read);
            assert!(wait_until(|| server.source.host_reads.load(Ordering::SeqCst) == 1, Duration::from_secs(2)));
            assert!(read().unwrap_err().contains("still in progress"));
            server.source.host_blocks.store(false, Ordering::SeqCst);
            assert_eq!(first.join().unwrap().unwrap().wall_ms, 1);
        });
        assert_eq!(read().unwrap().wall_ms, 1, "a second viewer shares the reading");

        server.source.frozen_ms.store(now + 1_000, Ordering::SeqCst);
        server.source.host_blocks.store(true, Ordering::SeqCst);
        thread::scope(|scope| {
            let refresh = scope.spawn(read);
            assert!(wait_until(|| server.source.host_reads.load(Ordering::SeqCst) == 2, Duration::from_secs(2)));
            let old = read().unwrap();
            assert_eq!((old.wall_ms, old.age_ms), (1, 1_000));
            assert!(server.call(Request::new(Operation::Status)).is_ok());
            server.source.host_blocks.store(false, Ordering::SeqCst);
            assert_eq!(refresh.join().unwrap().unwrap().wall_ms, 2);
        });
    }

    #[test]
    fn followers_and_trickled_requests_cannot_starve_other_clients() {
        let server = TestServer::start(pressure(PressureLevel::Normal), Vec::new());
        let open_follower = || {
            let mut stream = UnixStream::connect(&server.socket).unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            stream.write_all(b"{\"version\":1,\"op\":\"follow\"}\n").unwrap();
            let mut reader = BufReader::new(stream);
            let line = read_line_bounded(&mut reader, MAX_RESPONSE_BYTES).unwrap().unwrap();
            (reader, deser_json::from_str::<Response>(line.trim()).unwrap())
        };
        let followers: Vec<_> = (0..MAX_FOLLOWERS).map(|_| open_follower()).collect();
        assert!(followers.iter().all(|(_, response)| response.ok));
        assert_eq!(open_follower().1.error.as_deref(), Some(BUSY));
        assert!(server.call(Request::new(Operation::Status)).is_ok());

        let mut trickle = UnixStream::connect(&server.socket).unwrap();
        let started = Instant::now();
        while trickle.write_all(b" ").is_ok() && started.elapsed() < REQUEST_DEADLINE * 3 {
            thread::sleep(Duration::from_millis(100));
        }
        assert!(started.elapsed() < REQUEST_DEADLINE * 2, "a trickling client held its slot for {:?}", started.elapsed());
    }

    #[test]
    fn a_shared_collector_shows_each_user_the_host_and_only_their_own_processes() {
        const ALICE: u32 = 4_000_001;
        const BOB: u32 = 4_000_002;
        let source = FakeSource::new(pressure(PressureLevel::Critical), Vec::new());
        let shared = Shared::new(Tracker::new(RuleSettings::test(), Some("boot".to_owned()), Some("host".to_owned())), HEARTBEAT_INTERVAL, Access::AllUsers);
        shared.observe(|tracker| tracker.observe_pressure(pressure(PressureLevel::Critical)));
        // Alice's session runs a privileged child and one of Bob's.
        for tick in 0..=3 {
            let grown = 1_000_000 + tick * 1_000_000;
            let processes = vec![process(100, 1, 10, ALICE, 500), process(101, 100, 20, 0, grown), process(102, 100, 25, BOB, grown), process(200, 1, 30, BOB, 500), process(201, 200, 40, BOB, grown)];
            let scan = ProcessScan { mono_ms: tick * 1_000, wall_ms: tick * 1_000, listed: 5, denied: 0, elapsed_ms: 0, processes, complete: true };
            shared.observe(|tracker| {
                let events = tracker.observe_processes(&scan);
                if tick == 0 {
                    let root = tracker.live_key(100).unwrap();
                    let owner = Owner { run_id: Some("alice-run".to_owned()), agent: None, repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None };
                    tracker.register(root, Some(owner), 0, 0).unwrap();
                }
                events
            });
        }

        let subjects = |warnings: Vec<WarningView>| {
            let mut pids: Vec<Option<u32>> = warnings.into_iter().map(|warning| warning.subject.map(|subject| subject.key.pid)).collect();
            pids.sort();
            pids
        };
        let ask_from = |uid: u32, peer: Option<u32>, request: Request| {
            let viewer = Viewer::admit(Access::AllUsers, uid).unwrap();
            let mut response = handle_request(&shared, &source, &request, viewer, uid, peer);
            viewer.redact(&mut response);
            response
        };
        let ask = |uid: u32, request: Request| ask_from(uid, None, request);
        let about = |op: Operation, pid: u32| Request { pid: Some(pid), ..Request::new(op) };
        for (uid, growing, visible, other) in [(ALICE, [Some(101), Some(102)], vec![100, 101, 102], 200), (BOB, [Some(102), Some(201)], vec![102, 200, 201], 100)] {
            let expected = [None, growing[0], growing[1]];
            assert_eq!(subjects(ask(uid, Request::new(Operation::Warnings)).warnings.unwrap()), expected);
            let status = ask(uid, Request::new(Operation::Status)).status.unwrap();
            assert_eq!(subjects(status.active_warnings), expected);
            assert_eq!(subjects(status.recent_events), expected);
            let mut listed: Vec<u32> = ask(uid, Request::new(Operation::Ps)).processes.unwrap().iter().map(|view| view.key.pid).collect();
            listed.sort();
            assert_eq!(listed, visible);
            for op in [Operation::Explain, Operation::Warnings] {
                assert_eq!(ask(uid, about(op, other)).error.as_deref(), Some("pid is not currently observed"));
            }
        }
        assert_eq!(subjects(ask(0, Request::new(Operation::Warnings)).warnings.unwrap()), [None, Some(101), Some(102), Some(201)]);

        for op in [Operation::Status, Operation::Ps, Operation::Warnings, Operation::Explain] {
            let labelled = |uid: u32| deser_json::to_string(&ask(uid, about(op, 102))).unwrap().contains("alice-run");
            assert_eq!((labelled(ALICE), labelled(BOB)), (true, false), "{op:?}");
        }
        assert!(ask(ALICE, about(Operation::Warnings, 102)).registration.is_some());
        assert_eq!(ask(BOB, about(Operation::Warnings, 102)).registration, None);

        *source.processes.lock().unwrap() = vec![process(100, 1, 10, ALICE, 500), process(102, 100, 25, BOB, 500)];
        assert_eq!(ask_from(BOB, Some(102), about(Operation::Unregister, 100)).error.as_deref(), Some("registration not found"));
        assert!(ask_from(ALICE, Some(100), about(Operation::Unregister, 100)).ok);
        assert_eq!(Viewer::admit(Access::OwnUser, 0), None);
    }

    #[test]
    fn another_users_run_signals_are_hidden_from_the_user_of_a_process_in_it() {
        const ALICE: u32 = 4_000_001;
        const BOB: u32 = 4_000_002;
        let mut tracker = Tracker::new(RuleSettings::test(), None, None);
        let processes = vec![process(100, 1, 1, ALICE, 1), process(101, 100, 2, BOB, 1), process(200, 1, 3, BOB, 1)];
        tracker.observe_processes(&ProcessScan { mono_ms: 1, wall_ms: 1, listed: 3, denied: 0, elapsed_ms: 0, processes, complete: true });
        tracker.register(ProcessKey { pid: 100, start: 1 }, None, 1, 1).unwrap();
        let mut response = Response { processes: Some(tracker.processes(1)), ..Response::ok() };
        let signal = |kind| Signal { kind, observed: None, held_ms: 0 };
        for process in response.processes.iter_mut().flatten() {
            process.signals = vec![signal(SignalKind::SustainedCpu), signal(SignalKind::OutlivedRun)];
        }
        Viewer::User(BOB).redact(&mut response);
        let shown: Vec<_> = response.processes.unwrap().into_iter().filter(|process| process.uid == BOB).map(|process| process.signals).collect();
        assert_eq!(shown, vec![vec![signal(SignalKind::SustainedCpu)]; 2]);
    }

    #[test]
    fn a_shared_socket_needs_a_directory_only_its_owner_can_write() {
        let dir = std::env::temp_dir().join(format!("stats-shared-socket-{}", std::process::id()));
        let socket = dir.join("awareness.sock");
        assert_eq!(bind_listener(&socket, Access::AllUsers).unwrap_err().kind(), std::io::ErrorKind::NotFound);
        fs::create_dir_all(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o777)).unwrap();
        assert_eq!(bind_listener(&socket, Access::AllUsers).unwrap_err().kind(), std::io::ErrorKind::PermissionDenied);
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        let listener = bind_listener(&socket, Access::AllUsers).unwrap();
        assert_eq!(fs::metadata(&socket).unwrap().mode() & 0o777, 0o666);
        assert_eq!(fs::metadata(&dir).unwrap().mode() & 0o777, 0o755);
        drop(listener);
        fs::remove_dir_all(&dir).unwrap();
    }
}
