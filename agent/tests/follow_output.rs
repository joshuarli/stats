use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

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
    let mut follower = Command::new(env!("CARGO_BIN_EXE_stats")).args(["warnings", "--follow", "--socket"]).arg(&socket).stdout(Stdio::piped()).spawn().unwrap();
    std::thread::sleep(Duration::from_millis(300));
    assert!(follower.try_wait().unwrap().is_none(), "the follower must stay while its reader is present");
    drop(follower.stdout.take());
    let deadline = Instant::now() + Duration::from_secs(5);
    let status = loop {
        if let Some(status) = follower.try_wait().unwrap() {
            break Some(status);
        }
        if Instant::now() >= deadline {
            follower.kill().unwrap();
            follower.wait().unwrap();
            break None;
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    std::fs::remove_dir_all(&directory).unwrap();
    assert_eq!(status.and_then(|status| status.code()), Some(0));
}
