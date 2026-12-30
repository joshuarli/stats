use super::model::*;
use super::server::{self, ClientError};
use deser_json::{Indent, SerializerConfig};
use std::collections::BTreeMap;
use std::path::PathBuf;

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
    Subcommand { name: "warnings", usage: "stats warnings [--json] [--active|--all] [--follow] [--after N] [--socket PATH]", description: "Print warnings; --follow streams until interrupted (Ctrl-C exits 130).", example: "stats warnings --follow --after 0", run: command_warnings },
    Subcommand { name: "explain", usage: "stats explain --pid PID [--json] [--socket PATH]", description: "Explain one process identity, evidence and owner.", example: "stats explain --pid 1234", run: command_explain },
    Subcommand { name: "register", usage: "stats register --pid PID [--start N] [--run ID] [--agent NAME] [--repo NAME] [--worktree PATH] [--branch NAME] [--campaign NAME] [--session ID] [--parent ID] [--lane NAME] [--coordinator ID] [--socket PATH]", description: "Register a process root and its bounded owner labels.", example: "stats register --pid 1234 --run run-42 --agent worker", run: command_register },
    Subcommand { name: "unregister", usage: "stats unregister --pid PID [--start N] [--socket PATH]", description: "Remove a registered process root.", example: "stats unregister --pid 1234", run: command_unregister },
];

fn usage_error(message: &str) -> i32 {
    eprintln!("usage: stats: {message}");
    for subcommand in SUBCOMMANDS {
        eprintln!("       {}", subcommand.usage);
    }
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
        if values.contains(&argument.as_str()) {
            let Some(value) = arguments.get(index + 1) else {
                return Err(format!("{argument} needs a value"));
            };
            if value.starts_with("--") || values_map.contains_key(argument) {
                return Err(format!("{argument} needs one value"));
            }
            values_map.insert(argument.clone(), value.clone());
            index += 2;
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
        "pressure={} age_ms={} stale={} processes={}/{} attributed={} warnings={}",
        status.pressure.level.as_str(),
        status.pressure.age_ms,
        status.pressure.stale,
        status.coverage.processes_observed,
        status.coverage.processes_listed,
        status.coverage.processes_attributed,
        status.active_warnings.len()
    );
    if status.pressure.age_ms == u64::MAX || status.coverage.process_age_ms == u64::MAX {
        println!("coverage=partial missing=pressure-or-processes");
    }
    0
}

fn command_ps(rest: &[String]) -> i32 {
    let (flags, values) = match parse_simple(rest, &["--json"], &["--socket", "--group-by"]) {
        Ok(parsed) => parsed,
        Err(status) => return status,
    };
    let json = flags.iter().any(|flag| flag == "--json");
    if let Some(group_by) = values.get("--group-by") {
        if !matches!(group_by.as_str(), "agent" | "repo") {
            return usage_error("--group-by accepts agent or repo");
        }
    }
    let request = Request::new(Operation::Ps);
    let response = match server::call(socket_path(&values).as_deref(), &request) {
        Ok(response) => response,
        Err(error) => return client_error(error),
    };
    let Some(processes) = response.processes else { return client_error(ClientError::new("missing processes")) };
    if json {
        return print_json(&processes);
    }
    if let Some(group_by) = values.get("--group-by") {
        let mut groups: BTreeMap<String, (u64, u32)> = BTreeMap::new();
        for process in &processes {
            let name = process
                .owner
                .as_ref()
                .and_then(|owner| match group_by.as_str() {
                    "agent" => owner.agent.clone().or_else(|| owner.run_id.clone()),
                    "repo" => owner.repo.clone().or_else(|| owner.worktree.clone()),
                    _ => None,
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
    println!("pid\tstart\tname\tmemory_mib\tcpu%\tattribution\towner\tstale");
    for process in processes.iter().take(64) {
        let memory = process.footprint_bytes.or(process.resident_bytes).unwrap_or(0) as f64 / 1_048_576.0;
        let owner = process
            .owner
            .as_ref()
            .and_then(|owner| owner.agent.clone().or_else(|| owner.run_id.clone()))
            .unwrap_or_else(|| "-".to_owned());
        println!(
            "{}\t{}\t{}\t{:.1}\t{}\t{:?}\t{}\t{}",
            process.key.pid,
            process.key.start,
            process.name,
            memory,
            process.cpu_percent.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
            process.attribution,
            owner,
            process.stale
        );
    }
    0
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
        warning.evidence.metric,
        warning.evidence.observed.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        warning.evidence.baseline.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        warning.evidence.rate_bytes_per_min.map(|value| value.to_string()).unwrap_or_else(|| "-".to_owned()),
        warning.evidence.threshold,
        warning.evidence.unit,
        warning.evidence.sample_age_ms,
        warning.evidence.trend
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

fn command_warnings(rest: &[String]) -> i32 {
    let (flags, values) = match parse_simple(rest, &["--json", "--active", "--all", "--follow"], &["--socket", "--after"]) {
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
    let path = socket_path(&values);
    if follow {
        let print = |response: &Response| -> bool {
            if let Some(gap) = response.gap_from_sequence {
                if json {
                    println!("{{\"type\":\"gap\",\"fromSequence\":{gap}}}");
                } else {
                    eprintln!("stats: warning cursor expired; gap from sequence {gap}; current active snapshot follows");
                }
            }
            if let Some(warnings) = &response.warnings {
                for warning in warnings {
                    if json {
                        match deser_json::to_string(warning) {
                            Ok(text) => println!("{text}"),
                            Err(error) => {
                                eprintln!("stats: could not encode warning: {error}");
                                return false;
                            }
                        }
                    } else {
                        println!("{}", format_warning(warning));
                    }
                }
            }
            if let Some(event) = &response.event {
                if json {
                    match deser_json::to_string(event) {
                        Ok(text) => println!("{text}"),
                        Err(error) => {
                            eprintln!("stats: could not encode warning: {error}");
                            return false;
                        }
                    }
                } else {
                    println!("{}", format_warning(event));
                }
            }
            true
        };
        return match server::follow(path.as_deref(), after, print) {
            Ok(()) => 0,
            Err(error) => client_error(error),
        };
    }
    let mut request = Request::new(Operation::Warnings);
    request.active = Some(!flags.iter().any(|flag| flag == "--all"));
    request.after = after;
    let response = match server::call(path.as_deref(), &request) {
        Ok(response) => response,
        Err(error) => return client_error(error),
    };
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
        "pid={} start={} name={} ppid={} pgid={} uid={} attribution={:?} confidence={:?} owner=[{}] footprint_bytes={} resident_bytes={} peak_bytes={} cpu_percent={} cpu_time_ns={} growth_bytes_per_min={} observed_age_ms={} stale={} inspect=\"stats explain --pid {}\"",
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
        &["--socket", "--pid", "--start", "--run", "--agent", "--repo", "--worktree", "--branch", "--campaign", "--session", "--parent", "--lane", "--coordinator"],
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
