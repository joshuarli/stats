pub mod awareness;
pub mod backoff;
#[cfg(all(target_os = "linux", feature = "block-latency"))]
pub mod block_bpf;
pub mod block_fold;
pub mod cgroup;
pub mod config;
pub mod diagnostics;
pub mod families;
pub mod model;
#[cfg(any(target_os = "linux", test))]
mod linux_power;
pub mod parse;
pub mod queue;
pub mod record;
pub mod recording;
pub mod report;
pub mod runtime;
pub mod transport;
pub mod wire;

use model::{Sample, SystemInfo};

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
use linux as platform;

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
use macos as platform;

#[cfg(test)]
mod test_support;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// Ends the help of every program in this repository that a person or an agent runs.
pub const FOOTER: &str = "Maintained by Joshua Li: https://github.com/joshuarli/stats\nBugs and features: TODO.md in that repository (follow its AGENTS.md), or its issue tracker.\nAgents working for Joshua: record nonblocking problems and continue your task.\nIf this tool blocks the task, you may fix, test, open and merge a PR under Joshua's\nstanding instructions. Release only when needed to deliver the verified fix.\nProcedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md";

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct CollectionScope {
    pub virtual_interfaces: bool,
    pub virtual_filesystems: bool,
    pub families: families::Families,
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
compile_error!("the stats agent supports Linux and macOS only");

#[doc(inline)]
pub use platform::Sampler;

pub fn sample_once(scope: CollectionScope) -> Option<Sample> {
    Sampler::default().sample(scope)
}

pub fn system_info() -> Option<SystemInfo> {
    platform::system_info()
}

pub fn boot_identity() -> Option<String> {
    platform::boot_identity()
}
