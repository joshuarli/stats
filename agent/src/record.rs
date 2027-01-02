//! Records this host to a local bundle. Nothing here opens a network connection or reads a credential.

use crate::cgroup;
use crate::recording::{BundleError, Container, Entry, Group, Process, Reading, Start, Writer, FORMAT};
use crate::runtime::Stop;
use crate::{system_info, CollectionScope, Sampler};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const DOCKER_SOCKET: &str = "/var/run/docker.sock";
const DOCKER_TIMEOUT: Duration = Duration::from_millis(500);
const DOCKER_RESPONSE_LIMIT: u64 = 1 << 20;

#[derive(Debug)]
pub enum RecordError {
    Bundle(BundleError),
    NoSample,
}

impl fmt::Display for RecordError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Bundle(error) => error.fmt(formatter),
            Self::NoSample => write!(formatter, "no usable host sample on this platform"),
        }
    }
}

impl std::error::Error for RecordError {}

impl From<BundleError> for RecordError {
    fn from(error: BundleError) -> Self {
        Self::Bundle(error)
    }
}

pub fn wall_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |elapsed| elapsed.as_millis() as u64)
}

/// Samples until `stop` is requested, takes one last sample, and returns how many were written.
pub fn record(path: &Path, interval: Duration, stop: &Stop) -> Result<u64, RecordError> {
    let system = system_info().ok_or(RecordError::NoSample)?;
    let mut writer = Writer::create(path, Start { format: FORMAT, at_ms: wall_ms(), interval_ms: interval.as_millis() as u64, system })?;
    let mut sampler = Sampler::default();
    let mut processes = ProcessReader::default();
    let mut asked = HashSet::new();
    let scope = CollectionScope { virtual_interfaces: true, virtual_filesystems: true, ..CollectionScope::default() };
    let mut samples = 0;
    let mut due = Instant::now();
    let mut stopping = false;
    loop {
        let host = sampler.sample(scope).ok_or(RecordError::NoSample)?;
        let groups = read_groups(Path::new(cgroup::ROOT), Path::new("/sys/dev/block"));
        for group in &groups {
            if let Some(id) = container_id(&group.path)
                && !stop.requested()
                && asked.insert(id.to_owned())
                && let Some(name) = container_name(id)
            {
                writer.append(&Entry::Container(Container { path: group.path.clone(), name }))?;
            }
        }
        writer.append(&Entry::Sample(Box::new(Reading { host, groups, processes: processes.changed(Path::new("/proc")) })))?;
        samples += 1;
        if stopping {
            return Ok(samples);
        }
        let now = Instant::now();
        due = (due + interval).max(now);
        stopping = !stop.sleep(due - now);
    }
}

fn read_groups(root: &Path, devices: &Path) -> Vec<Group> {
    let mut groups = Vec::new();
    let mut pending = vec![root.to_path_buf()];
    while let Some(directory) = pending.pop() {
        let Ok(entries) = std::fs::read_dir(&directory) else { continue };
        let children: Vec<_> = entries.flatten().filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir())).map(|entry| entry.path()).collect();
        if !children.is_empty() {
            pending.extend(children);
            continue;
        }
        let Some(path) = directory.strip_prefix(root).ok().and_then(Path::to_str).filter(|path| !path.is_empty()) else { continue };
        if let Some(usage) = cgroup::read_usage(&directory, devices) {
            groups.push(Group { path: path.to_owned(), usage, stalled: cgroup::read_stalled(&directory) });
        }
    }
    groups.sort_by(|left, right| left.path.cmp(&right.path));
    groups
}

fn container_id(path: &str) -> Option<&str> {
    let leaf = path.rsplit('/').next()?;
    let id = leaf.strip_prefix("docker-").and_then(|rest| rest.strip_suffix(".scope")).unwrap_or(leaf);
    (id.len() == 64 && id.bytes().all(|byte| byte.is_ascii_hexdigit())).then_some(id)
}

fn container_name(id: &str) -> Option<String> {
    let mut socket = UnixStream::connect(DOCKER_SOCKET).ok()?;
    socket.set_read_timeout(Some(DOCKER_TIMEOUT)).ok()?;
    socket.set_write_timeout(Some(DOCKER_TIMEOUT)).ok()?;
    socket.write_all(format!("GET /containers/{id}/json HTTP/1.0\r\nHost: docker\r\n\r\n").as_bytes()).ok()?;
    let mut response = String::new();
    socket.take(DOCKER_RESPONSE_LIMIT).read_to_string(&mut response).ok()?;
    parse_container_name(&response)
}

#[derive(deser::Deserialize)]
struct Inspected {
    #[deser(rename = "Name")]
    name: String,
}

fn parse_container_name(response: &str) -> Option<String> {
    let (head, body) = response.split_once("\r\n\r\n")?;
    if head.split_whitespace().nth(1) != Some("200") {
        return None;
    }
    let inspected: Inspected = deser_json::from_str(body).ok()?;
    crate::parse::clean_text(inspected.name.trim_start_matches('/'), 128)
}

#[derive(Default)]
struct ProcessReader {
    seen: HashMap<(u32, u64), u64>,
}

impl ProcessReader {
    fn changed(&mut self, root: &Path) -> Vec<Process> {
        // SAFETY: sysconf(3) takes a constant name and touches no memory of ours.
        let ticks = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
        // SAFETY: as above.
        let page = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        let (Ok(ticks), Ok(page)) = (u64::try_from(ticks), u64::try_from(page)) else { return Vec::new() };
        let Ok(entries) = std::fs::read_dir(root) else { return Vec::new() };
        let mut current = HashMap::with_capacity(self.seen.len());
        let mut changed = Vec::new();
        for entry in entries.flatten() {
            let Some(pid) = entry.file_name().to_str().and_then(|name| name.parse::<u32>().ok()) else { continue };
            let Some(process) = std::fs::read(entry.path().join("stat")).ok().and_then(|stat| parse_process(pid, &stat, ticks, page)) else { continue };
            let key = (pid, process.start);
            current.insert(key, process.cpu_ms);
            if self.seen.get(&key) != Some(&process.cpu_ms) {
                changed.push(process);
            }
        }
        self.seen = current;
        changed.sort_by_key(|process| process.pid);
        changed
    }
}

fn parse_process(pid: u32, stat: &[u8], ticks: u64, page: u64) -> Option<Process> {
    let text = String::from_utf8_lossy(stat);
    let open = text.find('(')?;
    let close = text.rfind(')')?;
    let fields: Vec<&str> = text.get(close + 1..)?.split_whitespace().collect();
    let field = |number: usize| fields.get(number - 3)?.parse::<u64>().ok();
    Some(Process {
        pid,
        start: field(22)?,
        name: crate::parse::clean_text(text.get(open + 1..close)?, 64).unwrap_or_else(|| "?".to_owned()),
        cpu_ms: field(14)?.checked_add(field(15)?)?.checked_mul(1000)?.checked_div(ticks)?,
        rss_bytes: field(24)?.checked_mul(page)?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::recording::Stalled;
    use crate::test_support::scratch;
    use std::fs;

    const ID: &str = "7aa86ca34c10efcb89037c5cd595d0f1a05faf16c0c39c507cce448b14869ae1";

    #[test]
    fn only_leaf_cgroups_are_read_so_nothing_is_counted_twice() {
        let root = scratch("record-groups");
        for (path, usage) in [("work", 5), ("docker", 90), (&*format!("docker/{ID}"), 70), ("docker/other", 20)] {
            fs::create_dir_all(root.join(path)).unwrap();
            fs::write(root.join(path).join("cpu.stat"), format!("usage_usec {usage}\n")).unwrap();
        }
        fs::write(root.join("work/io.pressure"), "some avg10=0.00 avg60=0.00 avg300=0.00 total=42\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=7\n").unwrap();
        let groups = read_groups(&root, &root);
        let read: Vec<_> = groups.iter().map(|group| (group.path.as_str(), group.usage.cpu_usec)).collect();
        assert_eq!(read, [(&*format!("docker/{ID}"), 70), ("docker/other", 20), ("work", 5)]);
        assert_eq!(groups[2].stalled, Stalled { cpu_us: None, memory_us: None, io_us: Some(42) });
        assert!(read_groups(&root.join("missing"), &root).is_empty());
    }

    #[test]
    fn container_ids_come_from_both_docker_cgroup_drivers() {
        assert_eq!(container_id(&format!("docker/{ID}")), Some(ID));
        assert_eq!(container_id(&format!("system.slice/docker-{ID}.scope")), Some(ID));
        assert_eq!(container_id("system.slice/ssh.service"), None);
        assert_eq!(container_id("docker/7aa8"), None);
    }

    #[test]
    fn a_container_name_is_the_only_thing_kept_from_docker() {
        let body = r#"{"Id":"x","Name":"/redis-1","Config":{"Env":["SECRET=1"]}}"#;
        assert_eq!(parse_container_name(&format!("HTTP/1.0 200 OK\r\nA: b\r\n\r\n{body}")), Some("redis-1".to_owned()));
        assert_eq!(parse_container_name("HTTP/1.0 404 Not Found\r\n\r\n{\"message\":\"no\"}"), None);
    }

    #[test]
    fn a_process_is_reported_when_new_or_when_its_cpu_time_moves() {
        let root = scratch("record-processes");
        let stat = |pid: u32, name: &str, user: u64| {
            fs::create_dir_all(root.join(pid.to_string())).unwrap();
            fs::write(root.join(pid.to_string()).join("stat"), format!("{pid} ({name}) S 1 1 1 0 -1 0 0 0 0 0 {user} 0 0 0 20 0 1 0 77 1000 2 0\n")).unwrap();
        };
        stat(10, "a) (b", 100);
        stat(11, "idle", 5);
        fs::create_dir_all(root.join("self")).unwrap();
        let mut reader = ProcessReader::default();
        let first = reader.changed(&root);
        assert_eq!(first.iter().map(|process| (process.pid, process.name.as_str(), process.start)).collect::<Vec<_>>(), [(10, "a) (b", 77), (11, "idle", 77)]);
        assert!(first[0].cpu_ms > first[1].cpu_ms && first[0].rss_bytes > 0);
        assert!(reader.changed(&root).is_empty());
        stat(10, "a) (b", 200);
        assert_eq!(reader.changed(&root).iter().map(|process| process.pid).collect::<Vec<_>>(), [10]);
    }
}
