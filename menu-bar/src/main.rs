//! Menu bar viewer for the local Stats collector.

#[cfg(not(target_os = "macos"))]
compile_error!("stats-menu-bar draws with AppKit and builds only for macOS");

mod app;
mod format;
mod host;
mod model;
mod scene;
mod signal;

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{SystemTime, UNIX_EPOCH};

use deser::Deserialize;
use stats::awareness::host::HostReading;
use stats::awareness::model::{Operation, ProcessView, Request, StatusSnapshot};
use stats::awareness::server::call;

const HELP: &str = "\
Menu bar viewer for the local Stats collector: network, CPU, RAM and GPU, with
resource warnings and process owners in the RAM popup. It reads the collector's
socket and never samples the system itself. Selecting a process offers SIGTERM
and SIGKILL; nothing is ever signalled without that click.

usage: stats-menu-bar [--socket PATH]
       stats-menu-bar --fixture FILE --capture PNG --view VIEW
       stats-menu-bar --help | --version

options:
  --socket PATH   collector socket (default: $XDG_RUNTIME_DIR/stats/awareness-v1.sock
                  or $HOME/.local/state/stats/awareness-v1.sock)
  --fixture FILE  recorded collector replies to show instead of a live socket
  --capture PNG   render VIEW from the fixture into a PNG and exit
  --view VIEW     items, network, cpu, ram or gpu

examples:
  stats-menu-bar
  stats-menu-bar --fixture fixtures/fixture.json --capture ram.png --view ram

Exits 0 on success, 1 when a capture fails and 2 on a usage error.

";

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Kind {
    Network,
    Cpu,
    Ram,
    Gpu,
}

impl Kind {
    /// In menu bar order.
    pub const ALL: [Self; 4] = [Self::Network, Self::Cpu, Self::Ram, Self::Gpu];

    pub fn name(self) -> &'static str {
        match self {
            Self::Network => "network",
            Self::Cpu => "cpu",
            Self::Ram => "ram",
            Self::Gpu => "gpu",
        }
    }
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |elapsed| elapsed.as_millis() as u64)
}

/// One round of collector replies.
pub struct Poll {
    /// When the round began; the ages in `status` count from then.
    pub asked_ms: u64,
    pub status: StatusSnapshot,
    pub processes: Vec<ProcessView>,
    pub host: Option<HostReading>,
}

impl Poll {
    pub fn fetch(socket: Option<&Path>, with_processes: bool) -> Result<Self, String> {
        let asked_ms = now_ms();
        let ask = |operation| call(socket, &Request::new(operation)).map_err(|error| error.to_string());
        let status = ask(Operation::Status)?.status.ok_or("the collector sent no status")?;
        let processes = if with_processes { ask(Operation::Ps)?.processes.unwrap_or_default() } else { Vec::new() };
        let host = ask(Operation::Host)?.host;
        Ok(Self { asked_ms, status, processes, host })
    }
}

/// Recorded replies. The host readings are two seconds apart, oldest first.
#[derive(Deserialize)]
pub struct Fixture {
    pub status: StatusSnapshot,
    pub processes: Vec<ProcessView>,
    pub hosts: Vec<HostReading>,
}

impl Fixture {
    pub fn read(path: &Path) -> Result<Self, String> {
        let text = std::fs::read_to_string(path).map_err(|error| format!("{}: {error}", path.display()))?;
        deser_json::from_str(&text).map_err(|error| format!("{}: {error}", path.display()))
    }
}

fn usage(message: &str) -> ExitCode {
    eprintln!("stats-menu-bar: {message}; see stats-menu-bar --help");
    ExitCode::from(2)
}

fn main() -> ExitCode {
    let (mut socket, mut fixture, mut capture, mut view) = (None, None, None, None);
    let mut arguments = std::env::args_os().skip(1);
    while let Some(argument) = arguments.next() {
        let text = argument.to_string_lossy();
        let (name, value) = text.split_once('=').map_or((&*text, None), |(name, value)| (name, Some(value)));
        let option = match name {
            "--help" | "-h" => {
                println!("{HELP}{}", stats::FOOTER);
                return ExitCode::SUCCESS;
            }
            "--version" => {
                println!("stats-menu-bar {}", env!("CARGO_PKG_VERSION"));
                return ExitCode::SUCCESS;
            }
            "--socket" => &mut socket,
            "--fixture" => &mut fixture,
            "--capture" => &mut capture,
            "--view" => &mut view,
            _ => return usage(&format!("unknown argument {name}")),
        };
        if option.is_some() {
            return usage(&format!("{name} is given twice"));
        }
        *option = value.map(PathBuf::from).or_else(|| arguments.next().map(PathBuf::from));
        if option.is_none() {
            return usage(&format!("{name} needs a value"));
        }
    }
    let (fixture, capture, view) = match (fixture, capture, view) {
        (None, None, None) => {
            app::run(socket);
            return ExitCode::SUCCESS;
        }
        (Some(fixture), Some(capture), Some(view)) if socket.is_none() => (fixture, capture, view),
        _ => return usage("--fixture, --capture and --view go together, without --socket"),
    };
    let kind = Kind::ALL.into_iter().find(|kind| view.as_os_str() == kind.name());
    if kind.is_none() && view.as_os_str() != "items" {
        return usage("--view must be items, network, cpu, ram or gpu");
    }
    match Fixture::read(&fixture).and_then(|fixture| app::capture(fixture, kind, &capture)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("stats-menu-bar: {error}");
            ExitCode::FAILURE
        }
    }
}
