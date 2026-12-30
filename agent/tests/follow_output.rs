use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

struct Follower {
    process: Child,
    directory: std::path::PathBuf,
}

impl Drop for Follower {
    fn drop(&mut self) {
        let _ = self.process.kill();
        let _ = self.process.wait();
        let _ = std::fs::remove_dir_all(&self.directory);
    }
}

#[test]
fn a_follower_exits_after_its_reader_leaves_even_when_no_warning_arrives() {
    let directory = std::env::temp_dir().join(format!("stats-follow-{}", std::process::id()));
    std::fs::create_dir_all(&directory).unwrap();
    let socket = directory.join("f.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            BufReader::new(stream.try_clone().unwrap()).read_line(&mut String::new()).unwrap();
            while stream.write_all(b"{\"version\":1,\"ok\":true,\"stale\":false}\n").is_ok() {
                std::thread::sleep(Duration::from_millis(50));
            }
        }
    });
    let process = Command::new(env!("CARGO_BIN_EXE_stats")).args(["warnings", "--follow", "--socket"]).arg(&socket).stdout(Stdio::piped()).spawn().unwrap();
    let mut follower = Follower { process, directory };
    std::thread::sleep(Duration::from_millis(300));
    assert!(follower.process.try_wait().unwrap().is_none(), "the follower must stay while its reader is present");
    drop(follower.process.stdout.take());
    let deadline = Instant::now() + Duration::from_secs(5);
    let status = loop {
        if let Some(status) = follower.process.try_wait().unwrap() {
            break Some(status);
        }
        if Instant::now() >= deadline {
            break None;
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    assert_eq!(status.and_then(|status| status.code()), Some(0));
}
