//! Clicks and reads the running viewer while a stand-in collector answers it, first on an idle
//! host and then with its CPUs and memory exhausted. Run it only on a disposable machine that
//! lets programs control each other: it takes half as much memory again as the host has.
//!
//! usage: viewer_contention VIEWER AWARENESS_CONTENTION

use std::ffi::{CStr, OsStr, c_void};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, ExitCode};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU64, Ordering::SeqCst};
use std::thread::{self, sleep};
use std::time::{Duration, Instant};

use deser::Deserialize;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_foundation::{NSArray, NSString};
use stats::awareness::host::HostReading;
use stats::awareness::model::{Operation, ProcessView, Request, Response, StatusSnapshot};

const CYCLES: usize = 20;
const CLICK_LIMIT: Duration = Duration::from_secs(2);
const UPDATE_LIMIT: Duration = Duration::from_secs(5);
/// Below the viewer's five-second timeout, while a round of three requests outlasts its ten-second age limit.
const SLOW_REPLY_MS: u64 = 3_500;
const HOLD_BYTES: u64 = 512 << 20;

#[derive(Deserialize)]
struct Fixture {
    status: StatusSnapshot,
    processes: Vec<ProcessView>,
    hosts: Vec<HostReading>,
}

/// Answers one request at a time from the fixture, and names the warned process after the newest event.
#[derive(Default)]
struct Collector {
    event: AtomicU64,
    delay_ms: AtomicU64,
    /// A second request arrived before the first was answered.
    overlapped: AtomicBool,
    stopped: AtomicBool,
    /// The event in each status sent and when the status was read.
    sent: Mutex<Vec<(u64, Instant)>>,
}

impl Collector {
    fn serve(&self, listener: &UnixListener) {
        let fixture: Fixture = deser_json::from_str(include_str!("../fixtures/fixture.json")).unwrap();
        let mut waiting = None;
        loop {
            listener.set_nonblocking(false).unwrap();
            let stream = waiting.take().unwrap_or_else(|| listener.accept().unwrap().0);
            if self.stopped.load(SeqCst) {
                return;
            }
            let Some(response) = self.answer(&stream, &fixture) else { continue };
            sleep(Duration::from_millis(self.delay_ms.load(SeqCst)));
            listener.set_nonblocking(true).unwrap();
            waiting = listener.accept().ok().map(|(stream, _)| stream);
            if let Some(stream) = &waiting {
                stream.set_nonblocking(false).unwrap();
                self.overlapped.store(true, SeqCst);
            }
            let _ = writeln!(&stream, "{}", deser_json::to_string(&response).unwrap());
        }
    }

    /// None for a client that ended before it asked.
    fn answer(&self, stream: &UnixStream, fixture: &Fixture) -> Option<Response> {
        let mut line = String::new();
        if BufReader::new(stream).read_line(&mut line).ok()? == 0 {
            return None;
        }
        let request: Request = deser_json::from_str(line.trim()).unwrap();
        let mut response = Response::ok();
        match request.op {
            Operation::Status => {
                let event = self.event.load(SeqCst);
                self.sent.lock().unwrap().push((event, Instant::now()));
                let mut status = fixture.status.clone();
                (status.pressure.age_ms, status.coverage.process_age_ms) = (0, 0);
                status.active_warnings[0].subject.as_mut().unwrap().name = format!("event{event}");
                response.status = Some(status);
            }
            Operation::Ps => response.processes = Some(fixture.processes.clone()),
            Operation::Host => response.host = fixture.hosts.first().cloned(),
            other => panic!("the viewer asked for {other:?}"),
        }
        Some(response)
    }

    fn publish(&self) -> u64 {
        self.event.fetch_add(1, SeqCst) + 1
    }

    /// How old the newest status that carried `event` was at `time`.
    fn age(&self, event: u64, time: Instant) -> Duration {
        self.sent.lock().unwrap().iter().rev().find(|(sent, _)| *sent == event).map(|(_, read)| time.saturating_duration_since(*read)).expect("an event that was sent")
    }

    fn stop(&self, socket: &Path) {
        self.stopped.store(true, SeqCst);
        UnixStream::connect(socket).unwrap();
    }
}

type Element = Retained<AnyObject>;

type Trusted = unsafe extern "C" fn() -> u8;
type Create = unsafe extern "C" fn(libc::pid_t) -> *mut AnyObject;
type Copy = unsafe extern "C" fn(*const AnyObject, *const NSString, *mut *mut AnyObject) -> i32;
type Perform = unsafe extern "C" fn(*const AnyObject, *const NSString) -> i32;
type SetTimeout = unsafe extern "C" fn(*const AnyObject, f32) -> i32;

/// The accessibility calls that System Events uses, loaded by name because the link stubs omit them.
struct Accessibility {
    copy: Copy,
    perform: Perform,
    set_timeout: SetTimeout,
    viewer: Element,
    pid: libc::pid_t,
}

impl Accessibility {
    fn open(viewer: &Child) -> Self {
        // SAFETY: the path is NUL-terminated and the library is never closed.
        let library = unsafe { libc::dlopen(c"/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices".as_ptr(), libc::RTLD_LAZY) };
        assert!(!library.is_null(), "cannot load ApplicationServices");
        let symbol = |name: &CStr| {
            // SAFETY: the library is open and the name is NUL-terminated.
            let symbol = unsafe { libc::dlsym(library, name.as_ptr()) };
            assert!(!symbol.is_null(), "{name:?}");
            symbol
        };
        // SAFETY: the types repeat HIServices/AXUIElement.h, where a CFString is an NSString.
        let (trusted, create, copy, perform, set_timeout) = unsafe {
            (
                std::mem::transmute::<*mut c_void, Trusted>(symbol(c"AXIsProcessTrusted")),
                std::mem::transmute::<*mut c_void, Create>(symbol(c"AXUIElementCreateApplication")),
                std::mem::transmute::<*mut c_void, Copy>(symbol(c"AXUIElementCopyAttributeValue")),
                std::mem::transmute::<*mut c_void, Perform>(symbol(c"AXUIElementPerformAction")),
                std::mem::transmute::<*mut c_void, SetTimeout>(symbol(c"AXUIElementSetMessagingTimeout")),
            )
        };
        // SAFETY: it takes no arguments.
        assert!(unsafe { trusted() } != 0, "this program may not control other programs");
        let pid = viewer.id() as libc::pid_t;
        // SAFETY: it takes any PID and returns one reference, which this takes.
        let viewer = unsafe { Retained::from_raw(create(pid)) };
        Self { copy, perform, set_timeout, viewer: viewer.expect("an accessibility element"), pid }
    }

    fn attribute(&self, element: &AnyObject, name: &str) -> Option<Element> {
        let mut value = std::ptr::null_mut();
        // SAFETY: both objects are alive during the call and `value` is writable.
        let result = unsafe { (self.copy)(element, &*NSString::from_str(name), &mut value) };
        // SAFETY: a successful copy returns one reference, which this takes.
        if result == 0 { unsafe { Retained::from_raw(value) } } else { None }
    }

    fn list(&self, element: &AnyObject, name: &str) -> Vec<Element> {
        self.attribute(element, name).and_then(|value| value.downcast::<NSArray>().ok()).map_or_else(Vec::new, |array| array.to_vec())
    }

    fn text(&self, element: &AnyObject, name: &str) -> String {
        self.attribute(element, name).and_then(|value| value.downcast::<NSString>().ok()).map_or_else(String::new, |text| text.to_string())
    }

    fn describe(&self, element: &AnyObject, depth: usize) {
        println!("{:depth$}{} {:?} {:?}", "", self.text(element, "AXRole"), self.text(element, "AXTitle"), self.text(element, "AXDescription"));
        for child in self.list(element, "AXChildren") {
            self.describe(&child, depth + 2);
        }
    }

    fn memory_item(&self) -> Option<Element> {
        let bar = self.attribute(&self.viewer, "AXExtrasMenuBar")?;
        self.list(&bar, "AXChildren").into_iter().find(|item| self.text(item, "AXDescription") == "RAM")
    }

    fn click(&self) {
        let start = Instant::now();
        let item = self.memory_item().expect("the RAM item");
        let discovery = start.elapsed();
        let remaining = CLICK_LIMIT.checked_sub(discovery).expect("finding RAM exceeded the click budget");
        assert!(!remaining.is_zero());
        // SAFETY: this changes the timeout only on the retained AX element used for this press.
        let configured = unsafe { (self.set_timeout)(&*item, remaining.as_secs_f32()) };
        assert_eq!(configured, 0, "AXUIElementSetMessagingTimeout");
        // SAFETY: both objects are alive during the call.
        let result = unsafe { (self.perform)(&*item, &*NSString::from_str("AXPress")) };
        let elapsed = start.elapsed();
        assert_eq!(result, 0, "AXPress after {elapsed:?}, including {discovery:?} finding RAM");
        assert!(elapsed <= CLICK_LIMIT, "AXPress took {elapsed:?}, including {discovery:?} finding RAM");
    }

    /// What the open popup says.
    fn popup(&self) -> Option<String> {
        let mut elements = self.list(&self.viewer, "AXWindows");
        while let Some(element) = elements.pop() {
            let text = self.text(&element, "AXDescription");
            if text.contains("Collector: ") {
                return Some(text);
            }
            elements.extend(self.list(&element, "AXChildren"));
        }
        None
    }

    /// Closes the popup and opens it again. Returns when it was clicked open, how long the text took and the text.
    fn reopen(&self) -> (Instant, Duration, String) {
        self.click();
        wait(|| self.popup().is_none().then_some(())).expect("the popup did not close");
        let before = self.usage();
        let clicked = Instant::now();
        self.click();
        let pressed = clicked.elapsed();
        let mut reads = Vec::new();
        let popup = wait(|| {
            let started = Instant::now();
            let popup = self.popup();
            reads.push(started.elapsed().as_millis());
            popup
        });
        let took = clicked.elapsed();
        if took > CLICK_LIMIT / 4 {
            let after = self.usage();
            let late = LATE.lock().unwrap().iter().filter(|(woke, _)| *woke >= clicked).map(|(_, late)| late.as_millis()).max().unwrap_or(0);
            println!(
                "     slow click, {} ms: press {} ms, reads {reads:?} ms, this program woke up to {late} ms late, viewer used {} ms CPU, {} page-ins and {} faults",
                took.as_millis(),
                pressed.as_millis(),
                (after.0 - before.0) / 1_000_000,
                after.1 - before.1,
                after.2 - before.2
            );
        }
        (clicked, took, popup.expect("the popup did not open"))
    }

    /// The viewer's CPU time in nanoseconds, page-ins and page faults.
    // libc points to another crate for these three names, which work as they are.
    #[allow(deprecated)]
    fn usage(&self) -> (u64, i32, i32) {
        // SAFETY: the structure holds only integers, and the kernel writes at most its size.
        let (usage, timebase) = unsafe {
            let mut usage: libc::proc_taskinfo = std::mem::zeroed();
            let size = size_of::<libc::proc_taskinfo>() as libc::c_int;
            assert_eq!(libc::proc_pidinfo(self.pid, libc::PROC_PIDTASKINFO, 0, (&raw mut usage).cast(), size), size);
            let mut timebase = libc::mach_timebase_info { numer: 0, denom: 0 };
            libc::mach_timebase_info(&raw mut timebase);
            (usage, timebase)
        };
        let nanoseconds = (usage.pti_total_user + usage.pti_total_system) * u64::from(timebase.numer) / u64::from(timebase.denom);
        (nanoseconds, usage.pti_pageins, usage.pti_faults)
    }
}

/// When a thread of this program that sleeps 20 ms at a time woke more than 20 ms late, and by how much.
static LATE: Mutex<Vec<(Instant, Duration)>> = Mutex::new(Vec::new());

fn watch_own_delay() {
    loop {
        let asleep = Instant::now();
        sleep(Duration::from_millis(20));
        let late = asleep.elapsed().saturating_sub(Duration::from_millis(20));
        if late > Duration::from_millis(20) {
            LATE.lock().unwrap().push((Instant::now(), late));
        }
    }
}

fn wait<T>(mut check: impl FnMut() -> Option<T>) -> Option<T> {
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        let value = check();
        if value.is_some() || Instant::now() > deadline {
            return value;
        }
        sleep(Duration::from_millis(20));
    }
}

fn shown_event(popup: &str) -> Option<u64> {
    popup.split_once("event")?.1.split(' ').next()?.parse().ok()
}

/// The sample age in seconds and whether the popup calls it live.
fn shown_age(popup: &str) -> Option<(u64, bool)> {
    let (_, state) = popup.split_once("Collector: ")?;
    let age = state.strip_prefix("Live, ").or_else(|| state.strip_prefix("Stale, last sample "))?;
    Some((age.split(' ').next()?.parse().ok()?, state.starts_with("Live")))
}

fn report(name: &str, mut times: Vec<Duration>, limit: Duration) -> bool {
    times.sort();
    let (median, slowest) = (times[times.len() / 2], *times.last().unwrap());
    let held = slowest <= limit;
    println!("{} {name}: {} times, median {} ms, slowest {} ms, limit {} ms", if held { "ok  " } else { "FAIL" }, times.len(), median.as_millis(), slowest.as_millis(), limit.as_millis());
    held
}

fn expect(held: bool, what: &str) -> bool {
    println!("{} {what}", if held { "ok  " } else { "FAIL" });
    held
}

fn check(phase: &str, collector: &Collector, screen: &Accessibility, load: &mut Load) -> bool {
    let (mut clicks, mut updates) = (Vec::new(), Vec::new());
    for _ in 0..CYCLES {
        let (event, published) = (collector.publish(), Instant::now());
        let shown = wait(|| screen.popup().filter(|popup| shown_event(popup) == Some(event)));
        updates.push(if shown.is_some() { published.elapsed() } else { Duration::MAX });
        clicks.push(screen.reopen().1);
        load.sample();
    }
    let mut passed = report(&format!("{phase}: click to popup"), clicks, CLICK_LIMIT);
    passed &= report(&format!("{phase}: warning to popup"), updates, UPDATE_LIMIT);

    collector.delay_ms.store(SLOW_REPLY_MS, SeqCst);
    let (slow, mut clicks, mut ages, mut events) = (Instant::now(), Vec::new(), Vec::new(), Vec::new());
    // Long enough for the popup to show the reply of a slow round.
    while slow.elapsed() < Duration::from_millis(7 * SLOW_REPLY_MS) {
        collector.publish();
        let (clicked, took, popup) = screen.reopen();
        clicks.push(took);
        let (Some(event), Some((shown, live))) = (shown_event(&popup), shown_age(&popup)) else {
            passed = expect(false, &format!("the popup lost its warning or its age: {popup:?}"));
            break;
        };
        ages.push((collector.age(event, clicked).as_secs_f64(), took.as_secs_f64(), shown as f64, live));
        events.push(event);
        load.sample();
        sleep(Duration::from_millis(250));
    }
    println!("     {phase}: age at the click, click time, age shown and whether live: {ages:.1?}");
    passed &= report(&format!("{phase}: click to popup, collector slow"), clicks, CLICK_LIMIT);
    passed &= expect(ages.iter().any(|(real, ..)| *real > 11.0), "a sample grew too old while the collector was slow");
    passed &= expect(ages.iter().all(|(real, .., live)| !live || *real <= 10.5), "none older than 10 s was called live");
    // The age shown is rounded down, and the last fast rounds may have sent the same event twice.
    passed &= expect(ages.iter().all(|(real, took, shown, _)| *shown >= real - 1.5 && *shown <= real + took + 3.0), "the age shown was the real one");

    collector.delay_ms.store(0, SeqCst);
    let (event, published) = (collector.publish(), Instant::now());
    let recovered = wait(|| {
        let popup = screen.popup()?;
        let shown = shown_event(&popup)?;
        events.push(shown);
        (shown == event && shown_age(&popup)?.1).then_some(())
    });
    println!("     {phase}: recovered {} ms after the collector", published.elapsed().as_millis());
    // The round in flight may still wait for one slow reply.
    passed &= expect(recovered.is_some() && published.elapsed() <= Duration::from_millis(SLOW_REPLY_MS) + UPDATE_LIMIT, "the newest warning came back in time");
    passed &= expect(events.is_sorted(), "no older warning was shown after a newer one");
    passed &= expect(!collector.overlapped.load(SeqCst), "one request at a time");
    passed & load.held()
}

fn sysctl(name: &CStr) -> u64 {
    let (mut value, mut size) = (0_u64, size_of::<u64>());
    // SAFETY: the name is NUL-terminated and the kernel writes at most size bytes; a four-byte
    // value leaves the upper half zero on these little-endian hosts.
    let result = unsafe { libc::sysctlbyname(name.as_ptr(), (&raw mut value).cast(), &raw mut size, std::ptr::null_mut(), 0) };
    assert_eq!(result, 0, "{name:?}");
    value
}

/// Workers that together want half as much memory again as the host has.
#[derive(Default)]
struct Load {
    workers: Children,
    levels: Vec<u64>,
}

impl Load {
    fn start(program: &OsStr) -> Self {
        let count = sysctl(c"hw.memsize") * 3 / 2 / HOLD_BYTES;
        let workers = (0..count).map(|index| spawn(Command::new(program).args(["worker", "hold", &index.to_string()]))).collect();
        wait(|| (pressure() > 1).then_some(())).expect("the host is not under memory pressure");
        println!("     {count} workers on {} CPUs", sysctl(c"hw.ncpu"));
        Self { workers: Children(workers), levels: Vec::new() }
    }

    fn sample(&mut self) {
        self.levels.push(pressure());
    }

    /// Whether every worker still runs and the pressure lasted. True without workers.
    fn held(&mut self) -> bool {
        let count = self.workers.0.len();
        let alive = self.workers.0.iter_mut().filter_map(|worker| worker.try_wait().unwrap().is_none().then_some(())).count();
        let pressed = self.levels.iter().filter(|level| **level > 1).count();
        count == 0 || expect(alive == count && pressed * 10 >= self.levels.len() * 9, &format!("the load lasted: {alive} of {count} workers, pressure in {pressed} of {} samples", self.levels.len()))
    }
}

/// 1 is normal, 2 a warning and 4 critical.
fn pressure() -> u64 {
    sysctl(c"kern.memorystatus_vm_pressure_level")
}

/// The process group of every child, or 0 before the first.
static GROUP: AtomicI32 = AtomicI32::new(0);

fn spawn(command: &mut Command) -> Child {
    let child = command.process_group(GROUP.load(SeqCst)).spawn().unwrap();
    let _ = GROUP.compare_exchange(0, child.id() as libc::pid_t, SeqCst, SeqCst);
    child
}

/// Ends the children where `Drop` cannot: on a signal, and on a panic, which aborts a release build.
fn kill_group() {
    let group = GROUP.load(SeqCst);
    if group != 0 {
        // SAFETY: kill takes no pointer and may be called from a signal handler.
        unsafe { libc::kill(-group, libc::SIGKILL) };
    }
}

extern "C" fn stop(signal: libc::c_int) {
    kill_group();
    // SAFETY: _exit may be called from a signal handler.
    unsafe { libc::_exit(128 + signal) }
}

/// Children that end with this program.
#[derive(Default)]
struct Children(Vec<Child>);

impl Drop for Children {
    fn drop(&mut self) {
        for child in &mut self.0 {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

fn main() -> ExitCode {
    let arguments: Vec<_> = std::env::args_os().skip(1).collect();
    let [viewer, load] = &arguments[..] else {
        eprintln!("usage: viewer_contention VIEWER AWARENESS_CONTENTION");
        return ExitCode::from(2);
    };
    let print = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |panic| {
        print(panic);
        kill_group();
    }));
    for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
        // SAFETY: the handler makes only calls that are allowed in one.
        unsafe { libc::signal(signal, stop as extern "C" fn(libc::c_int) as libc::sighandler_t) };
    }

    thread::spawn(watch_own_delay);
    let socket = std::env::temp_dir().join("viewer.sock");
    let _ = std::fs::remove_file(&socket);
    let listener = UnixListener::bind(&socket).unwrap();
    let collector = Collector::default();
    let passed = thread::scope(|scope| {
        scope.spawn(|| collector.serve(&listener));
        let passed = {
            let viewer = Children(vec![spawn(Command::new(viewer).arg("--socket").arg(&socket))]);
            let screen = Accessibility::open(&viewer.0[0]);
            if wait(|| screen.memory_item()).is_none() {
                screen.describe(&screen.viewer, 0);
                panic!("the viewer has no RAM item");
            }
            screen.click();
            if wait(|| screen.popup().filter(|popup| shown_event(popup).is_some())).is_none() {
                screen.describe(&screen.viewer, 0);
                panic!("the RAM item opened no popup with a warning");
            }
            check("idle", &collector, &screen, &mut Load::default()) & check("contention", &collector, &screen, &mut Load::start(load))
        };
        collector.stop(&socket);
        passed
    });
    if passed { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}
