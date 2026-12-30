use super::model::*;
use super::platform::{PlatformSource, Source};
use super::store::{self, CHECKPOINT_FILE_NAME};
use super::tracker::{RuleSettings, Tracker};
use crate::runtime::Stop;
use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::mpsc::{SyncSender, TrySendError, sync_channel};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

pub const PRESSURE_INTERVAL: Duration = Duration::from_millis(2_000);
pub const PROCESS_INTERVAL: Duration = Duration::from_millis(2_000);
const MAX_REQUEST_BYTES: usize = 16_384;
const MAX_RESPONSE_BYTES: usize = 1_048_576;
const MAX_PS_PROCESSES: usize = 512;
const SUBSCRIBER_CAPACITY: usize = 32;
const MAX_CONNECTIONS: usize = 32;

struct Subscriber {
    id: u64,
    sender: SyncSender<WarningView>,
}

struct State {
    tracker: Tracker,
    subscribers: Vec<Subscriber>,
    next_subscriber: u64,
    subscriber_dropped: u64,
}

pub struct Shared {
    state: Mutex<State>,
    active_connections: std::sync::atomic::AtomicUsize,
}

impl Shared {
    fn new(tracker: Tracker) -> Self {
        Self {
            state: Mutex::new(State { tracker, subscribers: Vec::new(), next_subscriber: 1, subscriber_dropped: 0 }),
            active_connections: std::sync::atomic::AtomicUsize::new(0),
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn publish(&self, state: &mut State, events: &[WarningView]) {
        if events.is_empty() {
            return;
        }
        let mut kept = Vec::with_capacity(state.subscribers.len());
        let mut dropped = 0u64;
        for subscriber in state.subscribers.drain(..) {
            let mut delivered = true;
            for event in events {
                match subscriber.sender.try_send(event.clone()) {
                    Ok(()) => {}
                    Err(TrySendError::Full(_)) | Err(TrySendError::Disconnected(_)) => {
                        delivered = false;
                        break;
                    }
                }
            }
            if delivered {
                kept.push(subscriber);
            } else {
                dropped = dropped.saturating_add(1);
            }
        }
        state.subscribers = kept;
        if dropped > 0 {
            state.subscriber_dropped = state.subscriber_dropped.saturating_add(dropped);
            state.tracker.note_subscriber_dropped();
        }
    }
}

struct CheckpointWriter {
    path: PathBuf,
    lock: Mutex<()>,
    last_error_reported: Mutex<bool>,
}

impl CheckpointWriter {
    fn new(path: PathBuf) -> Self {
        Self { path, lock: Mutex::new(()), last_error_reported: Mutex::new(false) }
    }

    fn write(&self, revision: u64, checkpoint: &Checkpoint) -> Option<u64> {
        let _guard = self.lock.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        match store::save(&self.path, checkpoint) {
            Ok(()) => {
                *self.last_error_reported.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = false;
                Some(revision)
            }
            Err(error) => {
                let mut reported = self.last_error_reported.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                if !*reported {
                    *reported = true;
                    crate::diagnostics::line(format_args!("stats: awareness checkpoint write failed: {}", error.kind()));
                }
                None
            }
        }
    }
}

fn checkpoint_loop(shared: Arc<Shared>, writer: Arc<CheckpointWriter>, stop: &'static Stop) {
    let mut written = { shared.lock().tracker.revision() };
    let persist = |shared: &Shared, writer: &CheckpointWriter, written: &mut u64| {
        let candidate = {
            let state = shared.lock();
            let revision = state.tracker.revision();
            if revision == *written {
                None
            } else {
                Some((revision, state.tracker.checkpoint()))
            }
        };
        if let Some((revision, checkpoint)) = candidate {
            if let Some(value) = writer.write(revision, &checkpoint) {
                *written = value;
            }
        }
    };
    while stop.sleep(Duration::from_millis(150)) {
        persist(&shared, &writer, &mut written);
    }
    persist(&shared, &writer, &mut written);
}

pub struct ServiceHandle {
    threads: Vec<JoinHandle<()>>,
}

impl ServiceHandle {
    pub fn finish(self) {
        for thread in self.threads {
            let _ = thread.join();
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

fn ensure_socket_dir(path: &Path) -> std::io::Result<()> {
    let Some(dir) = path.parent() else {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "socket path has no parent"));
    };
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true).mode(0o700);
    builder.create(dir)?;
    let metadata = fs::symlink_metadata(dir)?;
    // SAFETY: geteuid takes no arguments and always succeeds.
    if !metadata.is_dir() || metadata.uid() != unsafe { libc::geteuid() } {
        return Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, "awareness socket directory is not owned by this user"));
    }
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    Ok(())
}

fn bind_listener(path: &Path) -> std::io::Result<UnixListener> {
    ensure_socket_dir(path)?;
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
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    Ok(listener)
}

pub struct ServiceOptions {
    pub socket_path: PathBuf,
    pub settings: RuleSettings,
    pub pressure_interval: Duration,
    pub process_interval: Duration,
    pub source: Arc<dyn Source>,
}

impl Default for ServiceOptions {
    fn default() -> Self {
        Self {
            socket_path: default_socket_path().unwrap_or_else(|| PathBuf::from("stats-awareness-v1.sock")),
            settings: RuleSettings::default(),
            pressure_interval: PRESSURE_INTERVAL,
            process_interval: PROCESS_INTERVAL,
            source: Arc::new(PlatformSource),
        }
    }
}

pub fn start(host_id: Option<String>, stop: &'static Stop) -> Option<ServiceHandle> {
    let socket_path = default_socket_path()?;
    let options = ServiceOptions { socket_path, ..ServiceOptions::default() };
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
    let listener = bind_listener(&options.socket_path)?;
    listener.set_nonblocking(true)?;
    let bound_metadata = fs::metadata(&options.socket_path)?;
    let bound_identity = (bound_metadata.dev(), bound_metadata.ino());
    let checkpoint_path = options.socket_path.parent().unwrap_or_else(|| Path::new(".")).join(CHECKPOINT_FILE_NAME);
    let mut tracker = Tracker::new(options.settings.clone(), boot_id.clone(), host_id);
    if let Some(checkpoint) = store::load(&checkpoint_path, boot_id.as_deref()) {
        let now = options.source.monotonic_ms().unwrap_or(0);
        tracker.restore_checkpoint(checkpoint, now);
    }
    let shared = Arc::new(Shared::new(tracker));
    let writer = Arc::new(CheckpointWriter::new(checkpoint_path));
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
        threads.push(thread::Builder::new().name("stats-awareness-checkpoint".to_owned()).spawn(move || checkpoint_loop(shared, writer, stop))?);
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
        let events = {
            let mut state = shared.lock();
            match reading {
                Some(reading) => state.tracker.observe_pressure(reading),
                None => {
                    let now = source.monotonic_ms().unwrap_or(0);
                    state.tracker.note_pressure_failure(now)
                }
            }
        };
        shared.publish(&mut shared.lock(), &events);
        let next = schedule_next(&shared, &mut scheduled, interval);
        if !stop.sleep(next.saturating_duration_since(Instant::now())) {
            break;
        }
    }
}

fn process_loop(shared: Arc<Shared>, interval: Duration, stop: &'static Stop, source: Arc<dyn Source>) {
    let mut scheduled = Instant::now();
    loop {
        let scan = source.scan_processes();
        let events = {
            let mut state = shared.lock();
            match scan {
                Some(scan) => {
                    let now = scan.mono_ms;
                    state.tracker.observe_processes(&scan, now)
                }
                None => {
                    let now = source.monotonic_ms().unwrap_or(0);
                    state.tracker.note_process_failure(now)
                }
            }
        };
        shared.publish(&mut shared.lock(), &events);
        let next = schedule_next(&shared, &mut scheduled, interval);
        if !stop.sleep(next.saturating_duration_since(Instant::now())) {
            break;
        }
    }
}

fn server_loop(listener: UnixListener, shared: Arc<Shared>, stop: &'static Stop, source: Arc<dyn Source>, path: PathBuf, bound_identity: (u64, u64)) {
    while !stop.requested() {
        match listener.accept() {
            Ok((stream, _)) => {
                if shared.active_connections.load(Ordering::SeqCst) >= MAX_CONNECTIONS {
                    drop(stream);
                    continue;
                }
                shared.active_connections.fetch_add(1, Ordering::SeqCst);
                let connection_shared = Arc::clone(&shared);
                let connection_source = Arc::clone(&source);
                let spawned = thread::Builder::new().name("stats-awareness-client".to_owned()).spawn(move || {
                    handle_connection(stream, &connection_shared, stop, connection_source.as_ref());
                    connection_shared.active_connections.fetch_sub(1, Ordering::SeqCst);
                });
                if spawned.is_err() {
                    shared.active_connections.fetch_sub(1, Ordering::SeqCst);
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                if !stop.sleep(Duration::from_millis(100)) {
                    break;
                }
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

fn write_response(stream: &mut UnixStream, response: &Response) -> std::io::Result<()> {
    let mut text = deser_json::to_string(response).map_err(std::io::Error::other)?;
    if text.len() > MAX_RESPONSE_BYTES {
        text = deser_json::to_string(&Response::error("response exceeds message limit")).map_err(std::io::Error::other)?;
    }
    text.push('\n');
    stream.write_all(text.as_bytes())?;
    stream.flush()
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

fn fresh_peer_rooted_at(source: &dyn Source, root: ProcessKey, peer_pid: u32) -> bool {
    let Some(scan) = source.scan_processes() else { return false };
    let by_pid: std::collections::HashMap<u32, &ProcessSnapshot> = scan.processes.iter().map(|snapshot| (snapshot.pid, snapshot)).collect();
    let Some(root_snapshot) = by_pid.get(&root.pid) else { return false };
    if root_snapshot.start != root.start {
        return false;
    }
    let mut current = peer_pid;
    let mut visited = std::collections::HashSet::new();
    for _ in 0..64 {
        if current == root.pid {
            return true;
        }
        if !visited.insert(current) {
            return false;
        }
        let Some(snapshot) = by_pid.get(&current) else { return false };
        if snapshot.ppid == 0 || snapshot.ppid == current {
            return false;
        }
        current = snapshot.ppid;
    }
    false
}

fn handle_connection(mut stream: UnixStream, shared: &Shared, stop: &'static Stop, source: &dyn Source) {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
    let Some((peer_uid, peer_pid)) = peer_credentials(&stream) else {
        let _ = write_response(&mut stream, &Response::error("peer credentials unavailable"));
        return;
    };
    // SAFETY: geteuid takes no arguments and always succeeds.
    if peer_uid != unsafe { libc::geteuid() } {
        let _ = write_response(&mut stream, &Response::error("access denied"));
        return;
    }
    let Ok(reader_stream) = stream.try_clone() else { return };
    let mut reader = BufReader::new(reader_stream);
    let line = match read_line_bounded(&mut reader, MAX_REQUEST_BYTES) {
        Ok(Some(line)) => line,
        Ok(None) => return,
        Err(error) => {
            let _ = write_response(&mut stream, &Response::error(format!("{error}")));
            return;
        }
    };
    let request: Request = match deser_json::from_str(line.trim()) {
        Ok(request) => request,
        Err(_) => {
            let _ = write_response(&mut stream, &Response::error("invalid request"));
            return;
        }
    };
    if request.version != PROTOCOL_VERSION {
        let _ = write_response(&mut stream, &Response::error("unsupported protocol version"));
        return;
    }
    if request.op == "follow" {
        handle_follow(stream, shared, stop, source, request);
        return;
    }
    let response = handle_request(shared, source, &request, peer_uid, peer_pid);
    let _ = write_response(&mut stream, &response);
}

fn handle_request(shared: &Shared, source: &dyn Source, request: &Request, peer_uid: u32, peer_pid: Option<u32>) -> Response {
    let now_mono = source.monotonic_ms().unwrap_or(0);
    let now_wall = source.wall_ms().unwrap_or(0);
    let mut state = shared.lock();
    match request.op.as_str() {
        "status" => {
            let mut status = state.tracker.status(now_mono, now_wall);
            status.coverage.subscriber_dropped = state.subscriber_dropped;
            let mut response = Response::ok();
            response.status = Some(status);
            response
        }
        "ps" => {
            if let Some(group_by) = request.group_by.as_deref() {
                if !matches!(group_by, "agent" | "repo" | "pid" | "owner") {
                    return Response::error("unsupported group_by");
                }
            }
            let mut processes = state.tracker.processes(now_mono);
            processes.truncate(MAX_PS_PROCESSES);
            let mut response = Response::ok();
            response.coverage = Some(state.tracker.coverage());
            response.processes = Some(processes);
            response
        }
        "warnings" => {
            let mut response = Response::ok();
            if let Some(after) = request.after {
                let (events, gap) = state.tracker.events_after(after);
                response.warnings = Some(events);
                response.gap_from_sequence = gap;
            } else if request.active.unwrap_or(true) {
                response.warnings = Some(state.tracker.active_warnings(now_mono));
            } else {
                let (events, gap) = state.tracker.events_after(0);
                response.warnings = Some(events);
                response.gap_from_sequence = gap;
            }
            response
        }
        "explain" => {
            let Some(pid) = request.pid else { return Response::error("pid is required") };
            match state.tracker.explain(pid, now_mono) {
                Some(view) => {
                    let mut response = Response::ok();
                    response.processes = Some(vec![view]);
                    response
                }
                None => Response::error("pid is not currently observed"),
            }
        }
        "register" => {
            let Some(input) = request.registration.as_ref() else { return Response::error("registration is required") };
            if let Err(error) = validate_owner(&input.owner) {
                return Response::error(error);
            }
            let Some(snapshot) = state.tracker.processes(now_mono).into_iter().find(|view| view.key.pid == input.pid) else {
                return Response::error("pid is not currently observed");
            };
            if snapshot.uid != peer_uid {
                return Response::error("pid is not owned by the peer user");
            }
            if let Some(start) = input.start {
                if start != snapshot.key.start {
                    return Response::error("pid identity does not match");
                }
            }
            let Some(peer_pid) = peer_pid.filter(|pid| *pid != 0) else {
                return Response::error("peer identity unavailable");
            };
            if peer_pid != input.pid {
                let tracked = state.tracker.is_ancestor_of_peer(snapshot.key, peer_pid);
                let fresh = {
                    drop(state);
                    let rooted = fresh_peer_rooted_at(source, snapshot.key, peer_pid);
                    state = shared.lock();
                    rooted
                };
                if !tracked && !fresh {
                    return Response::error("peer is not rooted at pid");
                }
            }
            match state.tracker.register(input.clone(), now_mono, now_wall) {
                Ok(registration) => {
                    let mut response = Response::ok();
                    response.registration = Some(registration);
                    response
                }
                Err(error) => Response::error(error),
            }
        }
        "unregister" => {
            let Some(pid) = request.pid else { return Response::error("pid is required") };
            let start = request.registration.as_ref().and_then(|registration| registration.start);
            let Some(root) = state.tracker.registration_root(pid, start) else {
                return Response::error("registration not found");
            };
            let Some(peer_pid) = peer_pid.filter(|pid| *pid != 0) else {
                return Response::error("peer identity unavailable");
            };
            if peer_pid != root.pid {
                let tracked = state.tracker.is_ancestor_of_peer(root, peer_pid);
                let fresh = {
                    drop(state);
                    let rooted = fresh_peer_rooted_at(source, root, peer_pid);
                    state = shared.lock();
                    rooted
                };
                if !tracked && !fresh {
                    return Response::error("peer is not rooted at pid");
                }
            }
            let removed = state.tracker.unregister(pid, start);
            if removed { Response::ok() } else { Response::error("registration not found") }
        }
        _ => Response::error("unsupported operation"),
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

fn handle_follow(mut stream: UnixStream, shared: &Shared, stop: &'static Stop, source: &dyn Source, request: Request) {
    let (subscriber_id, receiver, initial, last_sequence) = {
        let mut state = shared.lock();
        let (sender, receiver) = sync_channel::<WarningView>(SUBSCRIBER_CAPACITY);
        let id = state.next_subscriber;
        state.next_subscriber = state.next_subscriber.saturating_add(1);
        state.subscribers.push(Subscriber { id, sender });
        let now_mono = source.monotonic_ms().unwrap_or(0);
        let mut response = Response::ok();
        match request.after {
            Some(after) => {
                let (events, gap) = state.tracker.events_after(after);
                if let Some(gap) = gap {
                    response.warnings = Some(state.tracker.active_warnings(now_mono));
                    response.gap_from_sequence = Some(gap);
                } else {
                    response.warnings = Some(events);
                }
            }
            None => {
                response.warnings = Some(state.tracker.active_warnings(now_mono));
            }
        }
        let last_sequence = response
            .warnings
            .as_ref()
            .into_iter()
            .flatten()
            .map(|warning| warning.sequence)
            .max()
            .unwrap_or(request.after.unwrap_or(0));
        response.coverage = Some(state.tracker.coverage());
        (id, receiver, response, last_sequence)
    };
    if write_response(&mut stream, &initial).is_err() {
        remove_subscriber(shared, subscriber_id);
        return;
    }
    let mut last_sequence = last_sequence;
    loop {
        if stop.requested() {
            break;
        }
        match receiver.recv_timeout(Duration::from_millis(250)) {
            Ok(event) => {
                last_sequence = last_sequence.max(event.sequence);
                let mut response = Response::ok();
                response.event = Some(event);
                if write_response(&mut stream, &response).is_err() {
                    break;
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                if peer_closed(&stream) {
                    break;
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                let (warnings, gap, coverage) = {
                    let state = shared.lock();
                    let now_mono = source.monotonic_ms().unwrap_or(0);
                    let (_events, gap) = state.tracker.events_after(last_sequence);
                    let warnings = state.tracker.active_warnings(now_mono);
                    let coverage = state.tracker.coverage();
                    (warnings, gap, coverage)
                };
                let mut response = Response::ok();
                response.warnings = Some(warnings);
                response.gap_from_sequence = Some(gap.unwrap_or_else(|| last_sequence.saturating_add(1)));
                response.coverage = Some(coverage);
                let _ = write_response(&mut stream, &response);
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
pub enum ClientError {
    NoHome,
    Io(std::io::Error),
    Protocol(String),
    Server(String),
}

impl std::fmt::Display for ClientError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NoHome => formatter.write_str("HOME is not set"),
            Self::Io(error) => write!(formatter, "{error}"),
            Self::Protocol(error) => write!(formatter, "{error}"),
            Self::Server(error) => formatter.write_str(error),
        }
    }
}

impl std::error::Error for ClientError {}

impl From<std::io::Error> for ClientError {
    fn from(error: std::io::Error) -> Self {
        Self::Io(error)
    }
}

pub fn connect(path: Option<&Path>) -> Result<UnixStream, ClientError> {
    let path = match path {
        Some(path) => path.to_path_buf(),
        None => default_socket_path().ok_or(ClientError::NoHome)?,
    };
    Ok(UnixStream::connect(path)?)
}

pub fn call(path: Option<&Path>, request_value: &Request) -> Result<Response, ClientError> {
    let mut stream = connect(path)?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let line = request(&mut stream, request_value)?;
    let response: Response = deser_json::from_str(line.trim()).map_err(|error| ClientError::Protocol(format!("invalid server response: {error}")))?;
    if !response.ok {
        return Err(ClientError::Server(response.error.unwrap_or_else(|| "server rejected request".to_owned())));
    }
    Ok(response)
}

pub fn follow<F>(path: Option<&Path>, after: Option<u64>, mut on_event: F) -> Result<(), ClientError>
where
    F: FnMut(&Response) -> bool,
{
    let mut stream = connect(path)?;
    let mut req = Request::new("follow");
    req.after = after;
    let mut text = deser_json::to_string(&req).map_err(|error| ClientError::Protocol(error.to_string()))?;
    text.push('\n');
    stream.write_all(text.as_bytes())?;
    stream.flush()?;
    let mut reader = BufReader::new(stream.try_clone()?);
    while let Some(line) = read_line_bounded(&mut reader, MAX_RESPONSE_BYTES)? {
        let response: Response = deser_json::from_str(line.trim()).map_err(|error| ClientError::Protocol(format!("invalid server response: {error}")))?;
        if !response.ok {
            return Err(ClientError::Server(response.error.unwrap_or_else(|| "server rejected request".to_owned())));
        }
        if !on_event(&response) {
            break;
        }
    }
    Ok(())
}


#[cfg(test)]
mod tests {
    use super::*;
    use crate::awareness::platform::{self, PressureReading};
    use std::io::Read;
    use std::sync::atomic::AtomicU64;

    struct FakeSource {
        pressure: Mutex<Option<PressureReading>>,
        processes: Mutex<Vec<ProcessSnapshot>>,
    }

    impl FakeSource {
        fn new(pressure: PressureReading, processes: Vec<ProcessSnapshot>) -> Self {
            Self { pressure: Mutex::new(Some(pressure)), processes: Mutex::new(processes) }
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
            platform::monotonic_ms()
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
            static COUNTER: AtomicU64 = AtomicU64::new(1);
            let unique = format!("stats-awareness-test-{}-{}", std::process::id(), COUNTER.fetch_add(1, Ordering::SeqCst));
            let dir = std::env::temp_dir().join(&unique);
            let socket = dir.join("awareness.sock");
            let source = Arc::new(FakeSource::new(pressure, processes));
            let options = ServiceOptions {
                socket_path: socket.clone(),
                settings: test_settings(),
                pressure_interval: Duration::from_millis(15),
                process_interval: Duration::from_millis(15),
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
            let Ok(response) = server.call(Request::new("status")) else { return false };
            let status = response.status.unwrap();
            status.coverage.processes_observed == 2 && status.pressure.level == PressureLevel::Normal
        }, Duration::from_secs(2));
        assert!(ready, "service never observed fake processes");

        let metadata = fs::metadata(&server.socket).unwrap();
        assert_eq!(metadata.mode() & 0o777, 0o600);
        let dir_metadata = fs::metadata(server.dir.clone()).unwrap();
        assert_eq!(dir_metadata.mode() & 0o777, 0o700);

        let status = server.call(Request::new("status")).unwrap().status.unwrap();
        assert_eq!(status.version, PROTOCOL_VERSION);
        assert_eq!(status.boot_id.as_deref(), Some("test-boot"));
        assert_eq!(status.host_id.as_deref(), Some("host-test"));
        assert!(!status.pressure.stale);
        assert_eq!(status.coverage.processes_listed, 2);
        assert!(status.recent_events.is_empty());

        let mut register = Request::new("register");
        register.registration = Some(RegistrationInput {
            pid,
            start: Some(100),
            owner: Some(Owner { run_id: Some("run-1".to_owned()), agent: Some("worker".to_owned()), repo: Some("stats".to_owned()), worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }),
        });
        let registration = server.call(register).unwrap().registration.unwrap();
        assert_eq!(registration.root, ProcessKey { pid, start: 100 });
        assert_eq!(registration.owner.unwrap().run_id.as_deref(), Some("run-1"));

        let ps = server.call(Request::new("ps")).unwrap().processes.unwrap();
        let child = ps.iter().find(|view| view.key.pid == child_pid).unwrap();
        assert_eq!(child.attribution, Attribution::VerifiedDescendant);
        assert_eq!(child.owner.as_ref().unwrap().run_id.as_deref(), Some("run-1"));

        let mut explain = Request::new("explain");
        explain.pid = Some(child_pid);
        let explained = server.call(explain).unwrap().processes.unwrap().pop().unwrap();
        assert_eq!(explained.key, ProcessKey { pid: child_pid, start: 200 });
        assert_eq!(explained.owner.unwrap().agent.as_deref(), Some("worker"));

        let mut wrong_start = Request::new("register");
        wrong_start.registration = Some(RegistrationInput { pid, start: Some(101), owner: None });
        assert!(server.call(wrong_start).unwrap_err().to_string().contains("pid identity does not match"));

        let mut spoofed_root = Request::new("register");
        spoofed_root.registration = Some(RegistrationInput { pid: child_pid, start: Some(200), owner: None });
        assert!(server.call(spoofed_root).unwrap_err().to_string().contains("not rooted at pid"));

        let mut oversized = Request::new("register");
        oversized.registration = Some(RegistrationInput {
            pid,
            start: Some(100),
            owner: Some(Owner { run_id: Some("x".repeat(MAX_LABEL_BYTES + 1)), agent: None, repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }),
        });
        assert!(server.call(oversized).unwrap_err().to_string().contains("oversized"));

        let mut control = Request::new("register");
        control.registration = Some(RegistrationInput {
            pid,
            start: Some(100),
            owner: Some(Owner { run_id: Some("bad\nlabel".to_owned()), agent: None, repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }),
        });
        assert!(server.call(control).unwrap_err().to_string().contains("control"));

        server.source.set_pressure(PressureLevel::Critical);
        let open = wait_until(|| {
            let Ok(response) = server.call(Request::new("warnings")) else { return false };
            response.warnings.as_ref().is_some_and(|warnings| warnings.iter().any(|warning| warning.rule == RuleKind::HostPressureCritical && warning.transition == Transition::Opening))
        }, Duration::from_secs(2));
        assert!(open, "critical pressure did not open a warning");
        let warning = server.call(Request::new("warnings")).unwrap().warnings.unwrap().pop().unwrap();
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
        let mut unknown = Request::new("nope");
        unknown.version = 1;
        assert!(server.call(unknown).unwrap_err().to_string().contains("unsupported operation"));
        server.stop.request();
        follower.join().unwrap().unwrap();
        let state = server.source.pressure.lock().unwrap().clone().unwrap();
        assert_eq!(state.level, PressureLevel::Normal);
        assert!(wait_until(|| !server.socket.exists(), Duration::from_secs(1)));
    }

    #[test]
    fn restart_on_the_same_boot_reconciles_active_warning_and_registration_without_duplicate_opening() {
        static COUNTER: AtomicU64 = AtomicU64::new(100);
        let unique = format!("stats-awareness-restart-{}-{}", std::process::id(), COUNTER.fetch_add(1, Ordering::SeqCst));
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
        let first_options = ServiceOptions { socket_path: socket.clone(), settings: settings.clone(), pressure_interval: Duration::from_millis(15), process_interval: Duration::from_millis(15), source: first_source };
        let first = start_service(first_options, Some("host-test".to_owned()), stop_first).unwrap();
        assert!(wait_until(|| {
            let Ok(response) = call(Some(&socket), &Request::new("status")) else { return false };
            let status = response.status.unwrap();
            status.coverage.processes_observed == 2 && status.active_warnings.iter().any(|warning| warning.rule == RuleKind::HostPressureCritical)
        }, Duration::from_secs(2)));
        let mut register = Request::new("register");
        register.registration = Some(RegistrationInput {
            pid,
            start: Some(100),
            owner: Some(Owner { run_id: Some("run-restart".to_owned()), agent: Some("worker".to_owned()), repo: None, worktree: None, branch: None, campaign: None, session: None, parent: None, lane: None, coordinator: None }),
        });
        call(Some(&socket), &register).unwrap();
        let opening = call(Some(&socket), &Request::new("warnings")).unwrap().warnings.unwrap().pop().unwrap();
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
        let second_options = ServiceOptions { socket_path: socket.clone(), settings, pressure_interval: Duration::from_millis(15), process_interval: Duration::from_millis(15), source: second_source };
        let second = start_service(second_options, Some("host-test".to_owned()), stop_second).unwrap();
        assert!(wait_until(|| {
            let Ok(response) = call(Some(&socket), &Request::new("ps")) else { return false };
            let processes = response.processes.unwrap_or_default();
            processes.iter().any(|view| view.key.pid == child_pid && view.attribution == Attribution::VerifiedDescendant && view.owner.as_ref().and_then(|owner| owner.run_id.as_deref()) == Some("run-restart"))
        }, Duration::from_secs(2)), "restored registration did not attribute the child after restart");

        let mut all = Request::new("warnings");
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
        let server = TestServer::start(pressure(PressureLevel::Normal), vec![process(std::process::id(), 1, 100, unsafe { libc::geteuid() }, 1024)]);
        assert!(wait_until(|| server.call(Request::new("status")).is_ok(), Duration::from_secs(2)));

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

        assert!(server.call(Request::new("status")).is_ok());
    }

    #[test]
    fn slow_subscriber_is_dropped_with_dropped_coverage_and_listener_stays_responsive() {
        let shared = Arc::new(Shared::new(Tracker::new(test_settings(), Some("boot".to_owned()), Some("host".to_owned()))));
        let (sender, receiver) = sync_channel::<WarningView>(1);
        {
            let mut state = shared.lock();
            state.subscribers.push(Subscriber { id: 1, sender });
        }
        let opening = {
            let mut state = shared.lock();
            let events = state.tracker.observe_pressure(pressure(PressureLevel::Critical));
            shared.publish(&mut state, &events);
            events
        };
        assert_eq!(opening.len(), 1);
        let lost = {
            let mut state = shared.lock();
            let events = state.tracker.note_pressure_failure(3_000);
            shared.publish(&mut state, &events);
            events
        };
        assert_eq!(lost.len(), 1);
        let state = shared.lock();
        assert!(state.subscribers.is_empty());
        assert_eq!(state.subscriber_dropped, 1);
        assert_eq!(state.tracker.coverage().subscriber_dropped, 1);
        drop(state);
        let first = receiver.try_recv().unwrap();
        assert_eq!(first.transition, Transition::Opening);
        assert!(matches!(receiver.try_recv(), Err(std::sync::mpsc::TryRecvError::Disconnected)));
    }
}
