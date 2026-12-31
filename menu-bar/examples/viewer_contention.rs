//! Clicks and reads the running viewer while a stand-in collector answers it, first on an idle
//! host and then with its CPUs and memory exhausted. Run it only on a disposable machine that
//! lets programs control each other: it takes half as much memory again as the host has.
//!
//! usage: viewer_contention VIEWER AWARENESS_CONTENTION

use std::ffi::{CStr, c_char, c_void};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::Path;
use std::process::{Child, Command, ExitCode};
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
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
/// Below the viewer's five-second timeout, so that a round of three requests takes 12 seconds.
const SLOW_REPLY_MS: u64 = 4_000;
const HOLD_BYTES: u64 = 512 << 20;

#[derive(Deserialize)]
struct Fixture {
    status: StatusSnapshot,
    processes: Vec<ProcessView>,
    hosts: Vec<HostReading>,
}

/// Answers from the fixture and names the warned process after the newest event.
#[derive(Default)]
struct Collector {
    event: AtomicU64,
    delay_ms: AtomicU64,
    open: AtomicU64,
    most_open: AtomicU64,
    status_requests: Mutex<Vec<Instant>>,
}

impl Collector {
    fn start(socket: &Path) -> Arc<Self> {
        let listener = UnixListener::bind(socket).unwrap();
        let fixture: Fixture = deser_json::from_str(include_str!("../fixtures/fixture.json")).unwrap();
        let (collector, fixture) = (Arc::new(Self::default()), Arc::new(fixture));
        let shared = Arc::clone(&collector);
        thread::spawn(move || {
            for stream in listener.incoming() {
                let (collector, fixture) = (Arc::clone(&shared), Arc::clone(&fixture));
                thread::spawn(move || collector.answer(stream.unwrap(), &fixture));
            }
        });
        collector
    }

    fn answer(&self, mut stream: UnixStream, fixture: &Fixture) {
        self.most_open.fetch_max(self.open.fetch_add(1, SeqCst) + 1, SeqCst);
        let mut line = String::new();
        BufReader::new(&stream).read_line(&mut line).unwrap();
        let request: Request = deser_json::from_str(line.trim()).unwrap();
        if request.op == Operation::Status {
            self.status_requests.lock().unwrap().push(Instant::now());
        }
        let mut response = Response::ok();
        match request.op {
            Operation::Status => {
                let mut status = fixture.status.clone();
                (status.pressure.age_ms, status.coverage.process_age_ms) = (0, 0);
                status.active_warnings[0].subject.as_mut().unwrap().name = format!("event{}", self.event.load(SeqCst));
                response.status = Some(status);
            }
            Operation::Ps => response.processes = Some(fixture.processes.clone()),
            Operation::Host => response.host = fixture.hosts.first().cloned(),
            other => panic!("the viewer asked for {other:?}"),
        }
        sleep(Duration::from_millis(self.delay_ms.load(SeqCst)));
        self.open.fetch_sub(1, SeqCst);
        let _ = writeln!(stream, "{}", deser_json::to_string(&response).unwrap());
    }

    fn publish(&self) -> u64 {
        self.event.fetch_add(1, SeqCst) + 1
    }
}

type Element = Retained<AnyObject>;

/// The accessibility calls that System Events uses, loaded by name because the link stubs omit them.
struct Accessibility {
    copy: extern "C" fn(*const AnyObject, *const NSString, *mut *mut AnyObject) -> i32,
    perform: extern "C" fn(*const AnyObject, *const NSString) -> i32,
    viewer: Element,
}

fn symbol(name: &CStr) -> *mut c_void {
    let library: *const c_char = c"/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices".as_ptr();
    // SAFETY: both names are NUL-terminated.
    let symbol = unsafe { libc::dlsym(libc::dlopen(library, libc::RTLD_LAZY), name.as_ptr()) };
    assert!(!symbol.is_null(), "{name:?}");
    symbol
}

impl Accessibility {
    fn open(viewer: &Child) -> Self {
        // SAFETY: the signatures are those in HIServices/AXUIElement.h; a CFString is an NSString.
        unsafe {
            let trusted: extern "C" fn() -> u8 = std::mem::transmute(symbol(c"AXIsProcessTrusted"));
            assert!(trusted() != 0, "this program may not control other programs");
            let create: extern "C" fn(libc::pid_t) -> *mut AnyObject = std::mem::transmute(symbol(c"AXUIElementCreateApplication"));
            Self {
                copy: std::mem::transmute::<*mut c_void, extern "C" fn(*const AnyObject, *const NSString, *mut *mut AnyObject) -> i32>(symbol(c"AXUIElementCopyAttributeValue")),
                perform: std::mem::transmute::<*mut c_void, extern "C" fn(*const AnyObject, *const NSString) -> i32>(symbol(c"AXUIElementPerformAction")),
                viewer: Retained::from_raw(create(viewer.id() as libc::pid_t)).unwrap(),
            }
        }
    }

    fn attribute(&self, element: &AnyObject, name: &str) -> Option<Element> {
        let mut value = std::ptr::null_mut();
        let result = (self.copy)(element, &*NSString::from_str(name), &mut value);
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
        let item = self.memory_item().expect("the RAM item");
        assert_eq!((self.perform)(&*item, &*NSString::from_str("AXPress")), 0, "AXPress");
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

    /// Closes the popup and opens it again. The time is from the second click to readable text.
    fn reopen(&self) -> Duration {
        self.click();
        wait(|| self.popup().is_none().then_some(())).expect("the popup did not close");
        let clicked = Instant::now();
        self.click();
        wait(|| self.popup()).expect("the popup did not open");
        clicked.elapsed()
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

fn shown_event(popup: &str) -> u64 {
    popup.split_once("event").and_then(|(_, rest)| rest.split(' ').next()).unwrap().parse().unwrap()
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

fn check(phase: &str, collector: &Collector, screen: &Accessibility) -> bool {
    let (mut clicks, mut updates) = (Vec::new(), Vec::new());
    for _ in 0..CYCLES {
        let (event, published) = (collector.publish(), Instant::now());
        let shown = wait(|| screen.popup().filter(|popup| shown_event(popup) == event));
        updates.push(if shown.is_some() { published.elapsed() } else { Duration::MAX });
        clicks.push(screen.reopen());
    }
    let mut passed = report(&format!("{phase}: click to popup"), clicks, CLICK_LIMIT);
    passed &= report(&format!("{phase}: warning to popup"), updates, UPDATE_LIMIT);

    collector.delay_ms.store(SLOW_REPLY_MS, SeqCst);
    let asked = collector.status_requests.lock().unwrap().len();
    wait(|| (collector.status_requests.lock().unwrap().len() > asked).then_some(())).expect("the viewer stopped asking");
    let (slow, mut clicks, mut ages, mut events) = (Instant::now(), Vec::new(), Vec::new(), Vec::new());
    while slow.elapsed() < Duration::from_millis(3 * SLOW_REPLY_MS - 500) {
        collector.publish();
        clicks.push(screen.reopen());
        let popup = screen.popup().unwrap();
        ages.extend(shown_age(&popup));
        events.push(shown_event(&popup));
        sleep(Duration::from_millis(250));
    }
    println!("     {phase}: ages shown during one slow round, and whether live: {ages:?}");
    passed &= report(&format!("{phase}: click to popup, collector slow"), clicks, CLICK_LIMIT);
    passed &= expect(ages.iter().any(|(age, _)| *age >= 9), "the sample age kept counting");
    passed &= expect(ages.iter().all(|(age, live)| !live || *age <= 10), "no sample older than 10 s was called live");

    collector.delay_ms.store(0, SeqCst);
    let (event, published) = (collector.publish(), Instant::now());
    let recovered = wait(|| {
        let shown = shown_event(&screen.popup()?);
        events.push(shown);
        (shown == event).then_some(())
    });
    let asked = collector.status_requests.lock().unwrap().iter().filter(|at| **at > published).count();
    println!("     {phase}: recovered {} ms after the collector, {asked} rounds", published.elapsed().as_millis());
    // The round in flight may still wait for one slow reply.
    passed &= expect(recovered.is_some() && published.elapsed() <= Duration::from_millis(SLOW_REPLY_MS) + UPDATE_LIMIT, "the newest warning came back in time");
    passed &= expect(events.is_sorted(), "no older warning was shown after a newer one");
    passed & expect(collector.most_open.load(SeqCst) == 1, "one request at a time")
}

fn sysctl(name: &CStr) -> u64 {
    let (mut value, mut size) = (0_u64, size_of::<u64>());
    // SAFETY: the name is NUL-terminated and the kernel writes at most size bytes; a four-byte
    // value leaves the upper half zero on these little-endian hosts.
    let result = unsafe { libc::sysctlbyname(name.as_ptr(), (&raw mut value).cast(), &raw mut size, std::ptr::null_mut(), 0) };
    assert_eq!(result, 0, "{name:?}");
    value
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
    let socket = std::env::temp_dir().join("viewer.sock");
    let _ = std::fs::remove_file(&socket);
    let collector = Collector::start(&socket);
    let mut viewers = Children::default();
    viewers.0.push(Command::new(viewer).arg("--socket").arg(&socket).spawn().unwrap());
    let screen = Accessibility::open(&viewers.0[0]);
    if wait(|| screen.memory_item()).is_none() {
        screen.describe(&screen.viewer, 0);
        panic!("the viewer has no RAM item");
    }
    screen.click();
    if wait(|| screen.popup()).is_none() {
        screen.describe(&screen.viewer, 0);
        panic!("the RAM item opened no popup");
    }

    let mut passed = check("idle", &collector, &screen);
    let mut pool = Children::default();
    for index in 0..sysctl(c"hw.memsize") * 3 / 2 / HOLD_BYTES {
        pool.0.push(Command::new(load).args(["worker", "hold", &index.to_string()]).spawn().unwrap());
    }
    let level = wait(|| Some(sysctl(c"kern.memorystatus_vm_pressure_level")).filter(|level| *level > 1));
    passed &= expect(level.is_some(), &format!("the host is under memory pressure: level {level:?}, {} workers on {} CPUs", pool.0.len(), sysctl(c"hw.ncpu")));
    passed &= check("contention", &collector, &screen);
    println!("     memory pressure level at the end: {}", sysctl(c"kern.memorystatus_vm_pressure_level"));
    if passed { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}
