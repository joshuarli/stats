//! Signals a listed process when the user asks for it.

use stats::awareness::model::ProcessKey;
use stats::awareness::platform::process_start;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Signal {
    Terminate = libc::SIGTERM as isize,
    Kill = libc::SIGKILL as isize,
}

impl Signal {
    pub fn name(self) -> &'static str {
        match self {
            Self::Terminate => "SIGTERM",
            Self::Kill => "SIGKILL",
        }
    }
}

/// Signals the process only if its PID still belongs to the one that was listed.
pub fn send(key: ProcessKey, signal: Signal) -> Result<(), String> {
    let target = libc::pid_t::try_from(key.pid).ok().filter(|pid| *pid > 1).ok_or("this process cannot be signalled")?;
    if process_start(key.pid) != Some(key.start) {
        return Err("it has exited or cannot be read".to_owned());
    }
    // SAFETY: kill has no memory preconditions; target is one positive PID, never a group.
    match unsafe { libc::kill(target, signal as libc::c_int) } {
        0 => Ok(()),
        _ => Err(std::io::Error::last_os_error().to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::process::ExitStatusExt;
    use std::process::{Child, Command};

    fn sleeper() -> (Child, ProcessKey) {
        let child = Command::new("/bin/sleep").arg("30").spawn().unwrap();
        let key = ProcessKey { pid: child.id(), start: process_start(child.id()).unwrap() };
        (child, key)
    }

    #[test]
    fn each_signal_reaches_the_listed_process_once() {
        for signal in [Signal::Terminate, Signal::Kill] {
            let (mut child, key) = sleeper();
            send(key, signal).unwrap();
            assert_eq!(child.wait().unwrap().signal(), Some(signal as i32));
            assert_eq!(send(key, signal).unwrap_err(), "it has exited or cannot be read");
        }
    }

    #[test]
    fn a_reused_pid_is_not_signalled() {
        let (mut child, key) = sleeper();
        assert!(send(ProcessKey { start: key.start - 1, ..key }, Signal::Kill).is_err());
        assert!(child.try_wait().unwrap().is_none());
        child.kill().unwrap();
        child.wait().unwrap();
    }

    #[test]
    fn launchd_and_process_groups_are_never_signalled() {
        for pid in [0, 1, u32::MAX] {
            assert!(send(ProcessKey { pid, start: process_start(pid).unwrap_or(0) }, Signal::Terminate).is_err());
        }
    }
}
