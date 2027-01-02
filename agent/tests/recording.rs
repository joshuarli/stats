use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::thread;
use std::time::{Duration, Instant};

struct Scratch(PathBuf);

impl Scratch {
    fn new(label: &str) -> Self {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../.work/tmp/agent-tests").join(label).join(std::process::id().to_string());
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Recorder(Child);

impl Drop for Recorder {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn stats(arguments: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_stats")).args(arguments).env_clear().output().unwrap()
}

fn wait_for(what: &str, mut ready: impl FnMut() -> bool) {
    let begun = Instant::now();
    while !ready() {
        assert!(begun.elapsed() < Duration::from_secs(20), "timed out waiting for {what}");
        thread::sleep(Duration::from_millis(20));
    }
}

fn lines(bundle: &Path) -> usize {
    fs::read(bundle).map_or(0, |bytes| bytes.iter().filter(|byte| **byte == b'\n').count())
}

#[test]
fn a_marked_recording_is_private_stops_on_sigterm_and_reports_each_segment() {
    let scratch = Scratch::new("recording");
    let bundle = scratch.0.join("run.jsonl");
    let path = bundle.to_str().unwrap();
    let mut recorder = Recorder(Command::new(env!("CARGO_BIN_EXE_stats")).args(["--record", path, "100"]).env_clear().stderr(Stdio::null()).spawn().unwrap());
    wait_for("the first samples", || lines(&bundle) >= 3);
    assert_eq!(fs::metadata(&bundle).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(stats(&["--record", path, "100"]).status.code(), Some(1), "an existing bundle is never overwritten");

    for label in ["warm", "cold"] {
        assert!(stats(&["--mark", path, label]).status.success());
        let marked = lines(&bundle);
        wait_for("samples after the mark", || lines(&bundle) >= marked + 4);
    }
    // SAFETY: kill(2) takes a process id and a signal number; the child has not been reaped.
    assert_eq!(unsafe { libc::kill(recorder.0.id() as libc::pid_t, libc::SIGTERM) }, 0);
    assert_eq!(recorder.0.wait().unwrap().code(), Some(0));

    fs::OpenOptions::new().append(true).open(&bundle).unwrap().write_all(b"{\"sample\":{\"ho").unwrap();
    let json = stats(&["--report-json", path]);
    assert!(json.status.success());
    let json = String::from_utf8(json.stdout).unwrap();
    assert!(json.contains("\"damaged_lines\": 1"), "{json}");
    let position = |label: &str| json.find(&format!("\"label\": \"{label}\"")).unwrap_or_else(|| panic!("{label} is missing: {json}"));
    assert!(position("(before the first mark)") < position("warm") && position("warm") < position("cold"));
    let text = stats(&["--report", path]);
    assert!(text.status.success());
    assert!(String::from_utf8(text.stdout).unwrap().contains("1 unreadable lines were skipped"));

    let recorded = fs::read_to_string(&bundle).unwrap();
    assert!(recorded.contains("\"format\":1"));
    fs::write(&bundle, recorded.replacen("\"format\":1", "\"format\":2", 1)).unwrap();
    let newer = stats(&["--report", path]);
    assert_eq!(newer.status.code(), Some(1));
    assert!(String::from_utf8(newer.stderr).unwrap().contains("format 2 is not supported"));
}

#[test]
fn a_file_that_is_not_a_recording_is_refused_and_left_alone() {
    let scratch = Scratch::new("not-a-recording");
    let file = scratch.0.join("notes.txt");
    fs::write(&file, "hello\n").unwrap();
    let path = file.to_str().unwrap();
    for arguments in [&["--mark", path, "tests"][..], &["--report", path][..], &["--report-json", path][..]] {
        let output = stats(arguments);
        assert_eq!(output.status.code(), Some(1), "{arguments:?}");
        assert!(output.stdout.is_empty());
    }
    assert_eq!(fs::read_to_string(&file).unwrap(), "hello\n");
    assert_eq!(stats(&["--mark", path, ""]).status.code(), Some(2));
    let fast = scratch.0.join("fast.jsonl");
    let refused = stats(&["--record", fast.to_str().unwrap(), "99"]);
    assert_eq!(refused.status.code(), Some(2));
    assert!(String::from_utf8(refused.stderr).unwrap().contains("interval_ms must be 100-3600000"));
    assert!(!fast.exists());
}
