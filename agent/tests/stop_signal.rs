use std::fs;
use std::io::Read;
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

struct Scratch(PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Agent(Child);

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn owner_only(path: &Path, text: &str) {
    fs::write(path, text).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o600)).unwrap();
}

#[test]
fn sigterm_stops_a_sleeping_agent_at_once_and_it_exits_zero_after_its_final_flush() {
    let scratch = Scratch(Path::new(env!("CARGO_MANIFEST_DIR")).join("../.work/tmp/agent-tests/stop-signal").join(std::process::id().to_string()));
    let root = &scratch.0;
    fs::create_dir_all(root).unwrap();
    let token = root.join("token");
    let config = root.join("agent.json");
    let refused = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    owner_only(&token, "nft_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq");
    owner_only(&config, &format!(r#"{{"endpoint":"http://127.0.0.1:{refused}","hostId":"h_0123456789abcdef0123456789abcdef","tokenFile":"{}"}}"#, token.display()));

    let mut stopped = None;
    for startup in [300, 1_500, 6_000].map(Duration::from_millis) {
        let mut agent = Agent(Command::new(env!("CARGO_BIN_EXE_stats")).arg("--config").arg(&config).env_clear().stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::piped()).spawn().unwrap());
        thread::sleep(startup);
        // SAFETY: kill(2) takes a process id and a signal number; the child has not been reaped.
        assert_eq!(unsafe { libc::kill(agent.0.id() as libc::pid_t, libc::SIGTERM) }, 0);
        let signalled = Instant::now();
        let status = loop {
            if let Some(status) = agent.0.try_wait().unwrap() {
                break status;
            }
            assert!(signalled.elapsed() <= Duration::from_secs(20), "the agent was still running 20 s after SIGTERM");
            thread::sleep(Duration::from_millis(5));
        };
        if status.signal() == Some(libc::SIGTERM) {
            continue;
        }
        let mut stderr = String::new();
        agent.0.stderr.take().unwrap().read_to_string(&mut stderr).unwrap();
        stopped = Some((status, signalled.elapsed(), stderr));
        break;
    }

    let (status, elapsed, stderr) = stopped.expect("the agent installed its handlers within 6 s");
    assert_eq!(status.code(), Some(0), "{stderr}");
    assert!(elapsed < Duration::from_secs(10), "stopped after {elapsed:?}");
    assert!(stderr.contains("telemetry stopped: sampled=1 sample_failures=0 accepted=0 duplicates=0 rejected_by_server=0 dropped_local=1 upload_failures=1"), "{stderr}");
}
