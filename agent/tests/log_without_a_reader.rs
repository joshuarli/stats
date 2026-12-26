use std::fs;
use std::io::{self, PipeWriter, Read, Write};
use std::net::TcpListener;
use std::os::fd::AsRawFd;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

const WAIT: Duration = Duration::from_secs(20);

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

/// A server that is away for the first upload and stores the next ones; it reports how many samples it stored each time.
fn server() -> (u16, mpsc::Receiver<u8>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let (stored, samples) = mpsc::channel();
    thread::spawn(move || {
        for (index, stream) in listener.incoming().enumerate() {
            let mut stream = stream.unwrap();
            let mut request = Vec::new();
            let mut buffer = [0_u8; 4096];
            let body = loop {
                let read = stream.read(&mut buffer).unwrap();
                assert!(read > 0, "the request ended early");
                request.extend_from_slice(&buffer[..read]);
                let Some(end) = request.windows(4).position(|window| window == b"\r\n\r\n") else { continue };
                let head = String::from_utf8_lossy(&request[..end]).to_ascii_lowercase();
                let length: usize = head.lines().find_map(|line| line.strip_prefix("content-length:")).unwrap().trim().parse().unwrap();
                if request.len() == end + 4 + length {
                    break &request[end + 4..];
                }
            };
            if index == 0 {
                stream.write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                continue;
            }
            let count = body[38];
            stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/vnd.stats.ingest-ack.v2\r\nContent-Length: 8\r\nConnection: close\r\n\r\nSTA2\x02").unwrap();
            stream.write_all(&[count, 0, 0]).unwrap();
            if stored.send(count).is_err() {
                return;
            }
        }
    });
    (port, samples)
}

fn fill(pipe: &PipeWriter) {
    let mut pipe = pipe.try_clone().unwrap();
    // SAFETY: fcntl(2) with F_SETFL takes an open descriptor and an integer; the flag is taken back below.
    let flags = unsafe { libc::fcntl(pipe.as_raw_fd(), libc::F_GETFL) };
    assert_eq!(unsafe { libc::fcntl(pipe.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK) }, 0);
    while pipe.write(&[b'x'; 512]).is_ok() {}
    assert_eq!(unsafe { libc::fcntl(pipe.as_raw_fd(), libc::F_SETFL, flags) }, 0);
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Reader {
    Reads,
    Gone,
    Stuck,
}

fn run(reader: Reader) {
    let scratch = Scratch(Path::new(env!("CARGO_MANIFEST_DIR")).join("../.work/tmp/agent-tests/log-without-a-reader").join(format!("{}-{reader:?}", std::process::id())));
    let root = &scratch.0;
    fs::create_dir_all(root).unwrap();
    let token = root.join("token");
    let config = root.join("agent.json");
    let (port, samples) = server();
    owner_only(&token, "nft_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq");
    owner_only(&config, &format!(r#"{{"endpoint":"http://127.0.0.1:{port}","hostId":"h_0123456789abcdef0123456789abcdef","tokenFile":"{}","uploadIntervalMs":10000}}"#, token.display()));

    let (log, stderr) = io::pipe().unwrap();
    let log = (reader != Reader::Gone).then_some(log);
    if reader == Reader::Stuck {
        fill(&stderr);
    }
    let mut agent = Agent(Command::new(env!("CARGO_BIN_EXE_stats")).arg("--config").arg(&config).env_clear().stdin(Stdio::null()).stdout(Stdio::null()).stderr(stderr).spawn().unwrap());
    let stored = samples.recv_timeout(WAIT);
    let status = agent.0.try_wait().unwrap();
    assert!(stored.is_ok() && status.is_none(), "{reader:?}: the samples of the failed upload were not sent again, and the agent ended with {status:?}");

    // SAFETY: kill(2) takes a process id and a signal number; the child has not been reaped.
    assert_eq!(unsafe { libc::kill(agent.0.id() as libc::pid_t, libc::SIGTERM) }, 0);
    let signalled = Instant::now();
    let status = loop {
        if let Some(status) = agent.0.try_wait().unwrap() {
            break status;
        }
        assert!(signalled.elapsed() < WAIT, "{reader:?}: the agent was still running {WAIT:?} after SIGTERM");
        thread::sleep(Duration::from_millis(5));
    };
    assert_eq!(status.code(), Some(0), "{reader:?}: {status}");
    if let (Reader::Reads, Some(mut log)) = (reader, log) {
        let mut text = String::new();
        log.read_to_string(&mut text).unwrap();
        assert!(text.contains("stats: upload failed: retryable: server returned 503\n") && text.contains("telemetry stopped: sampled=1 "), "{text}");
    }
}

#[test]
fn an_agent_whose_log_nobody_reads_keeps_its_samples_and_goes_on() {
    thread::scope(|scope| {
        for reader in [Reader::Reads, Reader::Gone, Reader::Stuck] {
            scope.spawn(move || run(reader));
        }
    });
}
