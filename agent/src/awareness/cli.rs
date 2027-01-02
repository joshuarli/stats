use super::model::*;
use super::server::{self, ClientError};
use deser_json::{Indent, SerializerConfig};
use std::collections::BTreeMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::Duration;

const PS_ROWS: usize = 64;
const FOLLOW_RETRY: Duration = Duration::from_secs(2);

const PRETTY: SerializerConfig = SerializerConfig::builder().pretty(Indent::Spaces(2)).build();

pub struct Subcommand {
    pub name: &'static str,
    pub usage: &'static str,
    pub description: &'static str,
    pub example: &'static str,
    run: fn(&[String]) -> i32,
}

pub const SUBCOMMANDS: &[Subcommand] = &[
    Subcommand { name: "status", usage: "stats status [--json] [--socket PATH]", description: "Show pressure, freshness, coverage and active warnings.", example: "stats status --json", run: command_status },
    Subcommand { name: "ps", usage: "stats ps [--json] [--group-by agent|repo] [--socket PATH]", description: "List observed processes with ownership and attribution.", example: "stats ps --group-by agent", run: command_ps },
    Subcommand { name: "warnings", usage: "stats warnings [--json] [--active|--all] [--follow] [--after N] [--pid PID] [--socket PATH]", description: "Print warnings; --pid keeps host warnings and those about PID or its descendants, and excludes --follow; --follow streams until interrupted (Ctrl-C exits 130).", example: "stats warnings --follow", run: command_warnings },
    Subcommand { name: "explain", usage: "stats explain --pid PID [--json] [--socket PATH]", description: "Explain one process identity, evidence and owner.", example: "stats explain --pid 1234", run: command_explain },
    Subcommand { name: "register", usage: "stats register --pid PID [--start N] [--run ID] [--state running|completed|timed-out] [--timeout-seconds N] [--output-bytes N] [--agent NAME] [--repo NAME] [--worktree PATH] [--branch NAME] [--campaign NAME] [--session ID] [--parent ID] [--lane NAME] [--coordinator ID] [--socket PATH]", description: "Register a process root and its bounded owner labels.", example: "stats register --pid 1234 --run run-42 --agent worker", run: command_register },
    Subcommand { name: "unregister", usage: "stats unregister --pid PID [--start N] [--socket PATH]", description: "Remove a registered process root.", example: "stats unregister --pid 1234", run: command_unregister },
];

/// Every subcommand honors these, so its help states them.
pub const ENVIRONMENT: &str = "Without --socket the client uses $XDG_RUNTIME_DIR/stats/awareness-v1.sock, or $HOME/.local/state/stats/awareness-v1.sock when XDG_RUNTIME_DIR is unset; if no collector answers there, it uses the host's shared /run/stats/awareness-v1.sock.";

fn usage_error(message: &str) -> i32 {
    eprintln!("stats: {message}; run the command with --help for its usage");
    2
}

fn print_json<T: deser::Serialize>(value: &T) -> i32 {
    match PRETTY.to_string(value) {
        Ok(text) => {
            println!("{text}");
            0
        }
        Err(error) => {
            eprintln!("could not encode output: {error}");
            1
        }
    }
}

fn client_error(error: ClientError) -> i32 {
    eprintln!("stats: {error}");
    1
}

fn parse_options(arguments: &[String], flags: &[&str], values: &[&str]) -> Result<(Vec<String>, BTreeMap<String, String>), String> {
    let mut set = Vec::new();
    let mut values_map = BTreeMap::new();
    let mut index = 0;
    while index < arguments.len() {
        let argument = &arguments[index];
        if flags.contains(&argument.as_str()) {
            if set.contains(argument) {
                return Err(format!("duplicate option {argument}"));
            }
            set.push(argument.clone());
            index += 1;
            continue;
        }
        let (name, inline) = match argument.split_once('=') {
            Some((name, value)) => (name, Some(value)),
            None => (argument.as_str(), None),
        };
        if values.contains(&name) {
            let separate = arguments.get(index + 1).map(String::as_str).filter(|value| !value.starts_with("--"));
            let Some(value) = inline.or(separate) else {
                return Err(format!("{name} needs a value"));
            };
            if values_map.insert(name.to_owned(), value.to_owned()).is_some() {
                return Err(format!("duplicate option {name}"));
            }
            index += if inline.is_some() { 1 } else { 2 };
            continue;
        }
        return Err(format!("unexpected argument {argument}"));
    }
    Ok((set, values_map))
}

fn socket_path(values: &BTreeMap<String, String>) -> Option<PathBuf> {
    values.get("--socket").map(PathBuf::from)
}

pub fn run(arguments: &[String]) -> Option<i32> {
    let name = arguments.first()?.as_str();
    let subcommand = SUBCOMMANDS.iter().find(|subcommand| subcommand.name == name)?;
    if arguments[1..].iter().any(|argument| argument == "-h" || argument == "--help") {
        println!("Usage: {}\n\n{}\n{ENVIRONMENT}\n\nExample:\n  {}", subcommand.usage, subcommand.description, subcommand.example);
        return Some(0);
    }
    Some((subcommand.run)(&arguments[1..]))
}

fn parse_simple(rest: &[String], flags: &[&str], values: &[&str]) -> Result<(Vec<String>, BTreeMap<String, String>), i32> {
    parse_options(rest, flags, values).map_err(|error| usage_error(&error))
}

fn command_status(rest: &[String]) -> i32 {
    let (flags, values) = match parse_simple(rest, &["--json"], &["--socket"]) {
        Ok(parsed) => parsed,
        Err(status) => return status,
    };
    let json = flags.iter().any(|flag| flag == "--json");
    let request = Request::new(Operation::Status);
    let response = match server::call(socket_path(&values).as_deref(), &request) {
        Ok(response) => response,
        Err(error) => return client_error(error),
    };
    let Some(status) = response.status else { return client_error(ClientError::new("missing status")) };
    if json {
        return print_json(&status);
    }
    println!(
        "pressure={} pressure_age_ms={} process_age_ms={} stale={} processes={}/{} attributed={} warnings={} signals={}",
        status.pressure.level.as_str(),
        status.pressure.age_ms,
        status.coverage.process_age_ms,
        status.stale,
        status.coverage.processes_observed,
        status.coverage.processes_listed,
        status.coverage.processes_attributed,
        status.active_warnings.len(),
        signal_summary(&status.signals)
    );
    if status.pressure.age_ms == u64::MAX || status.coverage.process_age_ms == u64::MAX {
        println!("coverage=partial missing=pressure-or-processes");
    }
    0
}

#[derive(Clone, Copy)]
enum GroupBy {
    Agent,
    Repo,
}

fn command_ps(rest: &[String]) -> i32 {
    let (flags, values) = match parse_simple(rest, &["--json"], &["--socket", "--group-by"]) {
        Ok(parsed) => parsed,
        Err(status) => return status,
    };
    let json = flags.iter().any(|flag| flag == "--json");
    let group_by = match values.get("--group-by").map(String::as_str) {
        Some("agent") => Some(GroupBy::Agent),
        Some("repo") => Some(GroupBy::Repo),
        Some(_) => return usage_error("--group-by accepts agent or repo"),
        None => None,
    };
    let request = Request::new(Operation::Ps);
    let response = match server::call(socket_path(&values).as_deref(), &request) {
        Ok(response) => response,
        Err(error) => return client_error(error),
    };
    let Some(processes) = response.processes else { return client_error(ClientError::new("missing processes")) };
    if json {
        return print_json(&processes);
    }
    if let Some(group_by) = group_by {
        let mut groups: BTreeMap<String, (u64, u32)> = BTreeMap::new();
        for process in &processes {
            let name = process
                .owner
                .as_ref()
                .and_then(|owner| match group_by {
                    GroupBy::Agent => owner.agent.clone().or_else(|| owner.run_id.clone()),
                    GroupBy::Repo => owner.repo.clone().or_else(|| owner.worktree.clone()),
                })
                .unwrap_or_else(|| "unowned".to_owned());
            let memory = process.footprint_bytes.or(process.resident_bytes).unwrap_or(0);
            let entry = groups.entry(name).or_insert((0, 0));
            entry.0 = entry.0.saturating_add(memory);
            entry.1 = entry.1.saturating_add(1);
        }
        let mut rows: Vec<(String, u64, u32)> = groups.into_iter().map(|(name, (bytes, count))| (name, bytes, count)).collect();
        rows.sort_by(|left, right| right.1.cmp(&left.1).then_with(|| left.0.cmp(&right.0)));
        println!("group\tmemory_mib\tprocesses");
        for (name, bytes, count) in rows {
            println!("{name}\t{:.1}\t{count}", bytes as f64 / 1_048_576.0);
        }
        return 0;
    }
    println!("pid\tstart\tname\tmemory_mib\tcpu%\tattribution\towner\tstale\tsignals");
    for process in processes.iter().take(PS_ROWS) {
        let memory = process.footprint_bytes.or(process.resident_bytes).unwrap_or(0) as f64 / 1_048_576.0;
        let owner = process
            .owner
            .as_ref()
            .and_then(|owner| owner.agent.clone().or_else(|| owner.run_id.clone()))
            .unwrap_or_else(|| "-".to_owned());
        println!(
            "{}\t{}\t{}\t{:.1}\t{}\t{:?}\t{}\t{}\t{}",
            process.key.pid,
            process.key.start,
            process.name,
            memory,
            process.cpu_percent.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
            process.attribution,
            owner,
            process.stale,
            signal_summary(&process.signals)
        );
    }
    if processes.len() > PS_ROWS {
        eprintln!("stats: showing the largest {PS_ROWS} of {} processes; use --json for more", processes.len());
    }
    0
}

fn signal_summary(signals: &[Signal]) -> String {
    if signals.is_empty() {
        return "-".to_owned();
    }
    let parts: Vec<String> = signals
        .iter()
        .map(|signal| match signal.observed {
            Some(observed) => format!("{}={observed}:{}s", signal.kind.as_str(), signal.held_ms / 1_000),
            None => format!("{}:{}s", signal.kind.as_str(), signal.held_ms / 1_000),
        })
        .collect();
    parts.join(",")
}

fn owner_summary(owner: &Option<Owner>) -> String {
    let Some(owner) = owner else { return "none".to_owned() };
    let mut parts = Vec::new();
    for (label, value) in [
        ("run", &owner.run_id),
        ("agent", &owner.agent),
        ("repo", &owner.repo),
        ("worktree", &owner.worktree),
        ("branch", &owner.branch),
        ("campaign", &owner.campaign),
        ("session", &owner.session),
        ("parent", &owner.parent),
        ("lane", &owner.lane),
        ("coordinator", &owner.coordinator),
    ] {
        if let Some(value) = value {
            parts.push(format!("{label}={value}"));
        }
    }
    if parts.is_empty() { "none".to_owned() } else { parts.join(" ") }
}

fn format_warning(warning: &WarningView) -> String {
    let subject = warning
        .subject
        .as_ref()
        .map(|subject| format!("pid={} start={} name={} attribution={:?}", subject.key.pid, subject.key.start, subject.name, subject.attribution))
        .unwrap_or_else(|| "host".to_owned());
    let evidence = format!(
        "metric={} observed={} baseline={} rate_bytes_per_min={} threshold={} unit={} sample_age_ms={} trend={}",
        warning.evidence.metric.as_str(),
        warning.evidence.observed.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        warning.evidence.baseline.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        warning.evidence.rate_bytes_per_min.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        warning.evidence.threshold,
        warning.evidence.unit.as_str(),
        warning.evidence.sample_age_ms,
        warning.evidence.trend.as_str()
    );
    let inspect = warning.subject.as_ref().map(|subject| format!(" inspect=\"stats explain --pid {}\"", subject.key.pid)).unwrap_or_default();
    format!(
        "status={} severity={} rule={} transition={} confidence={:?} seq={} id={} stale={} stale_for_ms={} duration_ms={} subject=[{}] owner=[{}] evidence=[{}]{}",
        warning.status.as_str(),
        warning.severity.as_str(),
        warning.rule.as_str(),
        warning.transition.as_str(),
        warning.confidence,
        warning.sequence,
        warning.id,
        warning.stale,
        warning.stale_for_ms,
        warning.duration_ms,
        subject,
        owner_summary(&warning.owner),
        evidence,
        inspect
    )
}

struct Follower {
    json: bool,
    cursor: Option<u64>,
    stale: bool,
}

impl Follower {
    fn warning(&self, out: &mut impl Write, warning: &WarningView) -> std::io::Result<()> {
        if self.json {
            writeln!(out, "{}", deser_json::to_string(warning).map_err(std::io::Error::other)?)
        } else {
            writeln!(out, "{}", format_warning(warning))
        }
    }

    fn freshness(&mut self, out: &mut impl Write, stale: bool, reason: &str) -> std::io::Result<()> {
        if stale == self.stale {
            return Ok(());
        }
        self.stale = stale;
        if self.json {
            let reason = deser_json::to_string(&reason).map_err(std::io::Error::other)?;
            writeln!(out, "{{\"type\":\"freshness\",\"stale\":{stale},\"reason\":{reason}}}")
        } else {
            writeln!(out, "freshness stale={stale} reason=\"{reason}\"")
        }
    }

    fn frame(&mut self, out: &mut impl Write, response: &Response) -> std::io::Result<()> {
        if let Some(gap) = response.gap_from_sequence {
            if self.json {
                writeln!(out, "{{\"type\":\"gap\",\"fromSequence\":{gap}}}")?;
            } else {
                writeln!(out, "gap from_sequence={gap} next=active-snapshot")?;
            }
        }
        for warning in response.warnings.iter().flatten().chain(&response.event) {
            self.warning(out, warning)?;
        }
        self.cursor = response.event.as_ref().map(|event| event.sequence).or(response.cursor).or(self.cursor);
        if let Some(stale) = response.stale {
            self.freshness(out, stale, if stale { "collector samples are old" } else { "collector samples are current" })?;
        }
        out.flush()
    }
}

/// A reader that went away is otherwise noticed only by the next write, which may never come.
fn output_closed() -> bool {
    let mut output = libc::pollfd { fd: libc::STDOUT_FILENO, events: libc::POLLOUT, revents: 0 };
    // macOS reports a closed reader only when an event is requested, and POLLNVAL for /dev/null.
    // SAFETY: poll(2) reads and writes the one pollfd it is given.
    let ready = unsafe { libc::poll(&mut output, 1, 0) };
    ready > 0 && output.revents & (libc::POLLHUP | libc::POLLERR) != 0
}

/// Reconnects from the last cursor for as long as the output is open. A lost collector prints one
/// stale line; only a failure to connect the first time ends the command.
fn follow_warnings(path: Option<&Path>, after: Option<u64>, json: bool) -> i32 {
    let mut follower = Follower { json, cursor: after, stale: false };
    let mut connected = false;
    loop {
        let mut output = Ok(());
        let result = server::follow(path, follower.cursor, |response| {
            connected = true;
            output = follower.frame(&mut std::io::stdout().lock(), response);
            output.is_ok() && !output_closed()
        });
        if output_closed() {
            return 0;
        }
        if let Err(error) = result {
            if !connected {
                return client_error(error);
            }
            output = follower.freshness(&mut std::io::stdout().lock(), true, &error.to_string());
        }
        match output {
            Ok(()) => std::thread::sleep(FOLLOW_RETRY),
            Err(error) if error.kind() == std::io::ErrorKind::BrokenPipe => return 0,
            Err(error) => return client_error(error.into()),
        }
    }
}

fn command_warnings(rest: &[String]) -> i32 {
    let (flags, values) = match parse_simple(rest, &["--json", "--active", "--all", "--follow"], &["--socket", "--after", "--pid"]) {
        Ok(parsed) => parsed,
        Err(status) => return status,
    };
    let json = flags.iter().any(|flag| flag == "--json");
    let follow = flags.iter().any(|flag| flag == "--follow");
    if flags.iter().any(|flag| flag == "--active") && flags.iter().any(|flag| flag == "--all") {
        return usage_error("--active and --all are mutually exclusive");
    }
    let after = match values.get("--after") {
        Some(text) => match text.parse::<u64>() {
            Ok(value) => Some(value),
            Err(_) => return usage_error("--after needs a non-negative integer"),
        },
        None => None,
    };
    let pid = match values.get("--pid").map(|text| text.parse::<u32>()) {
        Some(Ok(_)) if follow => return usage_error("--pid cannot be combined with --follow"),
        Some(Ok(value)) => Some(value),
        Some(Err(_)) => return usage_error("--pid needs a process id"),
        None => None,
    };
    let path = socket_path(&values);
    if follow {
        return follow_warnings(path.as_deref(), after, json);
    }
    let mut request = Request::new(Operation::Warnings);
    request.active = Some(!flags.iter().any(|flag| flag == "--all"));
    request.after = after;
    request.pid = pid;
    let response = match server::call(path.as_deref(), &request) {
        Ok(response) => response,
        Err(error) => return client_error(error),
    };
    if let Some(gap) = response.gap_from_sequence {
        eprintln!("stats: cursor is outside the journal (oldest retained sequence {gap}); printing the active snapshot");
    }
    if response.stale == Some(true) {
        eprintln!("stats: collector samples are old; this list may be out of date");
    }
    let warnings = response.warnings.unwrap_or_default();
    if json {
        return print_json(&warnings);
    }
    for warning in warnings {
        println!("{}", format_warning(&warning));
    }
    0
}

fn command_explain(rest: &[String]) -> i32 {
    let (flags, values) = match parse_simple(rest, &["--json"], &["--socket", "--pid"]) {
        Ok(parsed) => parsed,
        Err(status) => return status,
    };
    let Some(pid_text) = values.get("--pid") else { return usage_error("explain requires --pid") };
    let Ok(pid) = pid_text.parse::<u32>() else { return usage_error("--pid needs a process id") };
    let json = flags.iter().any(|flag| flag == "--json");
    let mut request = Request::new(Operation::Explain);
    request.pid = Some(pid);
    let response = match server::call(socket_path(&values).as_deref(), &request) {
        Ok(response) => response,
        Err(error) => return client_error(error),
    };
    let Some(process) = response.processes.and_then(|mut processes| processes.pop()) else {
        return client_error(ClientError::new("missing process"));
    };
    if json {
        return print_json(&process);
    }
    println!(
        "pid={} start={} name={} ppid={} pgid={} uid={} attribution={:?} confidence={:?} owner=[{}] footprint_bytes={} resident_bytes={} peak_bytes={} cpu_percent={} cpu_time_ns={} growth_bytes_per_min={} signals={} observed_age_ms={} stale={} inspect=\"stats explain --pid {}\"",
        process.key.pid,
        process.key.start,
        process.name,
        process.ppid,
        process.pgid,
        process.uid,
        process.attribution,
        process.attribution_confidence,
        owner_summary(&process.owner),
        process.footprint_bytes.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        process.resident_bytes.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        process.peak_bytes.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        process.cpu_percent.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        process.cpu_time_ns.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        process.growth_bytes_per_min.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        signal_summary(&process.signals),
        process.observed_age_ms,
        process.stale,
        process.key.pid
    );
    0
}

fn command_register(rest: &[String]) -> i32 {
    let (flags, values) = match parse_simple(
        rest,
        &["--json"],
        &["--socket", "--pid", "--start", "--run", "--agent", "--repo", "--worktree", "--branch", "--campaign", "--session", "--parent", "--lane", "--coordinator", "--state", "--timeout-seconds", "--output-bytes"],
    ) {
        Ok(parsed) => parsed,
        Err(status) => return status,
    };
    let Some(pid_text) = values.get("--pid") else { return usage_error("register requires --pid") };
    let Ok(pid) = pid_text.parse::<u32>() else { return usage_error("--pid needs a process id") };
    let start = match values.get("--start") {
        Some(text) => match text.parse::<u64>() {
            Ok(value) => Some(value),
            Err(_) => return usage_error("--start needs a non-negative integer"),
        },
        None => None,
    };
    let owner = Owner {
        run_id: values.get("--run").cloned(),
        agent: values.get("--agent").cloned(),
        repo: values.get("--repo").cloned(),
        worktree: values.get("--worktree").cloned(),
        branch: values.get("--branch").cloned(),
        campaign: values.get("--campaign").cloned(),
        session: values.get("--session").cloned(),
        parent: values.get("--parent").cloned(),
        lane: values.get("--lane").cloned(),
        coordinator: values.get("--coordinator").cloned(),
    };
    let owner = if owner.is_empty() { None } else { Some(owner) };
    let mut request = Request::new(Operation::Register);
    if let Some(state) = values.get("--state") {
        let state = match state.as_str() {
            "running" => WorkloadState::Running,
            "completed" => WorkloadState::Completed,
            "timed-out" => WorkloadState::TimedOut,
            _ => return usage_error("invalid workload state"),
        };
        let number = |name: &str| values.get(name).map(|value| value.parse::<u64>()).transpose();
        let (Ok(timeout_seconds), Ok(output_bytes)) = (number("--timeout-seconds"), number("--output-bytes")) else {
            return usage_error("timeout and output must be unsigned integers");
        };
        request.workload = Some(Workload { state, timeout_seconds, output_bytes });
    } else if values.contains_key("--timeout-seconds") || values.contains_key("--output-bytes") {
        return usage_error("workload evidence requires --state");
    }
    request.registration = Some(RegistrationInput { pid, start, owner });
    let response = match server::call(socket_path(&values).as_deref(), &request) {
        Ok(response) => response,
        Err(error) => return client_error(error),
    };
    if flags.iter().any(|flag| flag == "--json") {
        if let Some(registration) = &response.registration {
            return print_json(registration);
        }
    }
    if let Some(registration) = response.registration {
        println!("registered pid={} start={} owner={}", registration.root.pid, registration.root.start, registration.owner.as_ref().and_then(|owner| owner.run_id.clone().or_else(|| owner.agent.clone())).unwrap_or_else(|| "-".to_owned()));
    }
    0
}

fn command_unregister(rest: &[String]) -> i32 {
    let (flags, values) = match parse_simple(rest, &["--json"], &["--socket", "--pid", "--start"]) {
        Ok(parsed) => parsed,
        Err(status) => return status,
    };
    let Some(pid_text) = values.get("--pid") else { return usage_error("unregister requires --pid") };
    let Ok(pid) = pid_text.parse::<u32>() else { return usage_error("--pid needs a process id") };
    let start = match values.get("--start") {
        Some(text) => match text.parse::<u64>() {
            Ok(value) => Some(value),
            Err(_) => return usage_error("--start needs a non-negative integer"),
        },
        None => None,
    };
    let mut request = Request::new(Operation::Unregister);
    request.pid = Some(pid);
    request.registration = Some(RegistrationInput { pid, start, owner: None });
    let response = match server::call(socket_path(&values).as_deref(), &request) {
        Ok(response) => response,
        Err(error) => return client_error(error),
    };
    if flags.iter().any(|flag| flag == "--json") {
        return print_json(&response);
    }
    println!("unregistered pid={pid}");
    0
}
