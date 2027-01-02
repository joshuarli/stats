use std::ffi::CString;
use std::fmt;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};

/// PIPE_BUF: a pipe that is ready for writing has room for this much.
const MAX_LINE: usize = if cfg!(target_os = "linux") { 4096 } else { 512 };

/// Writes one line to standard error, or drops it. `eprintln!` panics when the log cannot be written, because its disk is full or its reader is gone, and a panic
/// aborts the agent with every queued sample; it waits when nobody reads the log, and uploads and the stop wait with it.
pub fn line(message: fmt::Arguments<'_>) {
    match reopen(libc::STDERR_FILENO) {
        Some(own) => write_line(own.as_raw_fd(), message),
        None => write_line(libc::STDERR_FILENO, message),
    }
}

/// Opens a pipe or a terminal a second time, so that a write to it never waits: another writer may take the room first. The descriptor itself is shared with
/// whoever started the agent and stays as it is. A regular file never waits, and opened again it would start at its beginning.
fn reopen(out: RawFd) -> Option<OwnedFd> {
    // SAFETY: stat is plain data that fstat(2) fills, and isatty(3) only looks at the descriptor.
    let waits = unsafe {
        let mut stat: libc::stat = std::mem::zeroed();
        (libc::fstat(out, &raw mut stat) == 0 && stat.st_mode & libc::S_IFMT == libc::S_IFIFO) || libc::isatty(out) == 1
    };
    let path = CString::new(format!("/dev/fd/{out}")).ok().filter(|_| waits)?;
    // SAFETY: open(2) takes a live NUL-terminated path, and nothing else owns the descriptor it returns.
    unsafe {
        let own = libc::open(path.as_ptr(), libc::O_WRONLY | libc::O_NONBLOCK | libc::O_NOCTTY | libc::O_CLOEXEC);
        (own >= 0).then(|| OwnedFd::from_raw_fd(own))
    }
}

fn write_line(out: RawFd, message: fmt::Arguments<'_>) {
    let mut bytes = message.to_string().into_bytes();
    bytes.truncate(MAX_LINE - 1);
    bytes.push(b'\n');
    let mut ready = libc::pollfd { fd: out, events: libc::POLLOUT, revents: 0 };
    // SAFETY: poll(2) reads and writes the one pollfd it is given and does not wait; write(2) reads a live buffer. A failure loses this line only.
    unsafe {
        if libc::poll(&raw mut ready, 1, 0) == 1 && ready.revents & libc::POLLOUT != 0 {
            libc::write(out, bytes.as_ptr().cast(), bytes.len());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::scratch;
    use std::fs;
    use std::io::{Read, Seek, Write};

    #[test]
    fn a_line_that_cannot_be_written_is_dropped() {
        let (reader, writer) = std::io::pipe().unwrap();
        drop(reader);
        write_line(writer.as_raw_fd(), format_args!("no reader"));

        let (mut reader, writer) = std::io::pipe().unwrap();
        let own = reopen(writer.as_raw_fd());
        let out = own.as_ref().map_or(writer.as_raw_fd(), AsRawFd::as_raw_fd);
        for index in 0..1000 {
            write_line(out, format_args!("{index} {}", "x".repeat(2 * MAX_LINE)));
        }
        drop((own, writer));
        let mut text = String::new();
        reader.read_to_string(&mut text).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        assert!(text.ends_with('\n') && (1..1000).contains(&lines.len()), "{} lines", lines.len());
        assert!(lines.iter().enumerate().all(|(index, line)| line.len() == MAX_LINE - 1 && line.starts_with(&format!("{index} "))), "a line is cut in two");
    }

    #[test]
    fn a_line_goes_to_the_end_of_an_ordinary_file() {
        let root = scratch("diagnostics");
        let path = root.join("stats.log");
        let mut file = fs::File::options().read(true).write(true).create(true).truncate(true).open(&path).unwrap();
        file.write_all(b"before\n").unwrap();
        assert!(reopen(file.as_raw_fd()).is_none());
        write_line(file.as_raw_fd(), format_args!("stats: {}", 7));
        file.rewind().unwrap();
        let mut text = String::new();
        file.read_to_string(&mut text).unwrap();
        assert_eq!(text, "before\nstats: 7\n");
    }
}
