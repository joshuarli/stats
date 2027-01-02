##! Offline help for the read-only commands available through a loopback proxy.
use native_series
use rollout

## Supported read-only commands.
export enum Topic { Projects, Hosts, Deployments, Compare, Services, ServicesUsage, CheckHosts, NativeSeries, ServiceCheck, ObserveRollouts }
enum Key { Json, Origin, Help, Name, Window, Retired, Limit, Before, Project, Deployment, HostNames, MaxAge, Family, Settle, Within }
enum Kind { Flag, Value(Str), Required(Str, Str) }
type Option = {key: Key, flag: Str, alias: Str?, kind: Kind, description: Str}
type CommandSpec = {topic: Topic, name: Str, options: List[Option]}
## Parsed command options, before endpoint-specific validation.
export type Input = {topic: Topic, name: Str?, project: Str?, deployment: Str?, origin: Str?, machine: Bool, retired: Bool, limit: Str?, before: Str?, window: Str?, host_names: Str?, max_age: Str?, family: Str?, settle: Str?, within: Str?}
## Help is handled immediately; a command or legacy probe is returned to the caller.
export enum Decision { Handled(Int), Run(Input), Legacy }

pure common() -> List[Option] {
  [{key: .Json, flag: "--json", alias: null, kind: .Flag, description: "print one statsctl/1 JSON document on stdout"},
   {key: .Origin, flag: "--origin", alias: null, kind: .Required("URL", "http://127.0.0.1:8787"), description: "authenticated loopback proxy with an explicit port (required)"},
   {key: .Help, flag: "--help", alias: "-h", kind: .Flag, description: "print this help and exit; works offline"}]
}

pure local(value: Topic) -> List[Option] {
  match value {
    Hosts => [
      {key: .Name, flag: "--name", alias: null, kind: .Value("NAME"), description: "only hosts with exactly this name"},
      {key: .Window, flag: "--window", alias: null, kind: .Value("SPAN"), description: "add each machine's use over a trailing window, one of 1h, 6h, 24h, 7d, 30d"},
      {key: .Retired, flag: "--retired", alias: null, kind: .Flag, description: "list retired hosts instead of live ones"},
      {key: .Limit, flag: "--limit", alias: null, kind: .Value("N"), description: "with --retired, hosts per page from 1 to 500 (default: 100)"},
      {key: .Before, flag: "--before", alias: null, kind: .Value("CURSOR"), description: "with --retired, payload.next of the previous page"},
    ]
    Deployments => [{key: .Project, flag: "--project", alias: null, kind: .Required("ID", "stats"), description: "project id from `statsctl projects` (required)"}]
    Compare => [
      {key: .Project, flag: "--project", alias: null, kind: .Required("ID", "stats"), description: "project id from `statsctl projects` (required)"},
      {key: .Deployment, flag: "--deployment", alias: null, kind: .Required("ID", "DEPLOYMENT_ID"), description: "deployment id from `statsctl deployments`, or latest (required)"},
      {key: .Window, flag: "--window", alias: null, kind: .Value("SPAN"), description: "trailing window, one of 1h, 6h, 24h; UTC, half-open [from, to) (default 1h)"},
    ]
    ServicesUsage => [{key: .Window, flag: "--window", alias: null, kind: .Value("RANGE"), description: "window ending now: 1h, 6h, 24h, 7d, 30d (default 1h)"}]
    ServiceCheck => [{key: .Name, flag: "--service", alias: null, kind: .Required("NAME", "stats-node"), description: "service name from `statsctl services` (required)"}]
    NativeSeries => [
      {key: .Family, flag: "--family", alias: null, kind: .Value("FAMILY"), description: "one of " + [f"{family}" for family in native_series.families()].join(", ")},
      {key: .Window, flag: "--window", alias: null, kind: .Value("RANGE"), description: "trailing window ending now: 1h, 6h, 24h, 7d, 30d (default 1h)"},
    ]
    CheckHosts => [
      {key: .HostNames, flag: "--hosts", alias: null, kind: .Required("NAMES", "threadripper"), description: "comma-separated names of expected online hosts (required)"},
      {key: .MaxAge, flag: "--max-age", alias: null, kind: .Value("SPAN"), description: "maximum age of the latest host receipt, for every host (default: 2m, or the registered interval of a host with a collection profile)"},
    ]
    ObserveRollouts => [
      {key: .Project, flag: "--project", alias: null, kind: .Value("SERVICE"), description: "one observed service: " + rollout.observed_services().join(", ") + " (default: every observed service with deployment history)"},
      {key: .Settle, flag: "--settle", alias: null, kind: .Value("SPAN"), description: f"minimum rollout age (default: {rollout.DEFAULT_WINDOW.settle})"},
      {key: .Within, flag: "--within", alias: null, kind: .Value("SPAN"), description: f"maximum rollout age (default: {rollout.DEFAULT_WINDOW.within})"},
    ]
    Projects | Services => []
  }
}

pure option_lines(specs: List[Option]) -> Str {
  var width = 0
  let labels = collect {
    for option in specs {
      let suffix = match option.kind { Flag => "", Value(label) | Required(label, _) => " " + label }
      yield option.flag + suffix
    }
  }
  for label in labels { if label.byte_len() > width { width = label.byte_len() } }
  let lines: List[Str] = collect {
    for i in range(specs.len()) {
      let label = labels[i]
      let padding = "                                "[..width + 2 - label.byte_len()]
      yield "  " + label + padding + specs[i].description
    }
  }
  lines.join("\n")
}

pure topic(value: Str) -> Topic? {
  let topics: List[Topic] = [.Projects, .Hosts, .Deployments, .Compare, .Services, .ServicesUsage, .CheckHosts, .NativeSeries, .ServiceCheck, .ObserveRollouts]
  for selected in topics { return selected when descriptor(selected).name == value }
  null
}

pure topic_name(value: Topic) -> Str {
  match value { Projects => "projects", Hosts => "hosts", Deployments => "deployments", Compare => "compare", Services => "services", ServicesUsage => "services usage", CheckHosts => "check hosts", NativeSeries => "native series", ServiceCheck => "service check", ObserveRollouts => "observe rollouts" }
}

pure descriptor(value: Topic) -> CommandSpec { CommandSpec(value, topic_name(value), local(value)) }

pure section_base(value: Topic) -> Str {
  match value {
    Projects => r"""list the projects the stats origin monitors

Lists every configured project with its Worker and the freshness of its analytics collector.
Start here to learn the project ids that other commands take as --project.

access: read-only
targets: authenticated loopback proxy"""
    Hosts => r"""list registered hosts with their states, profiles and use, or the retired ones

Lists every host that is not retired: id, name, state by the server's rules, collection profile, and the last receipt. Names can repeat; the id is the identity. A host in any state but reporting is missing telemetry.
With --window it adds what each machine did: CPU, memory, disk, filesystem and network levels as mean and peak over every stored rollup, how much of the window samples cover, and which levels reached constraintRule. Hosts retired within the window are included, because they were capacity for part of it.
With --retired it lists retired hosts instead, newest retirement first, with the time and reason. A retired host's history stays readable by its id until it expires.

access: read-only
targets: authenticated loopback proxy"""
    Deployments => r"""list a project's deployments with their version ids

Lists deployments from the server's recorded history, newest first, with versions, source, and sync state.
Each deployment carries, for the 1h, 6h, and 24h comparison windows, whether the windows around it are free of other deployments (clean), overlapped by others (overlap), or lack a known stable baseline (no-baseline).
Only clean windows can give a comparison that is not confounded by another release.

access: read-only
targets: authenticated loopback proxy"""
    Compare => r"""compare one deployment against the window before it

Reports the server comparison for one exact deployment: before and after windows, invocations, per-metric deltas, and the verdict with its reasons.
This is descriptive, not acceptance: it exits 0 whenever the read succeeds, whatever the verdicts say. Use `statsctl verify` for a pre-registered decision.
--deployment latest resolves once to the newest deployment id in the recorded history and reports the id it used.

access: read-only
targets: authenticated loopback proxy"""
    ServiceCheck => r"""check a service's health, latest marker, and whether an incident is happening now

Reads the service, its latest recorded health probe, its deployment history, and the probe's state changes of the last 7 days (time, status, HTTP status, reason).
Also says whether an incident is happening now. incident.state is incident when an operation's failure share is far above its baseline and has stayed there for at least 3 minutes, with the onset, duration, current share, baseline, threshold and sample sizes; cancelling when cancellations jumped above their baseline without an incident; silent when a producer stopped sending interval frames without a final one and nothing replaced it; insufficient-coverage when fewer producers report than the service expects and none is known to have gone silent, so ok cannot be claimed; unknown when coverage cannot tell; stopped after a clean shutdown; idle when producers send only heartbeats; ok otherwise. A service with expected producer instances configured does not read silent while at least that many lifetimes report. incident.coverage gives the expected, reported and missing producers and the window, whatever the state.
Exit 7 when health is down or missing or an incident is happening, 5 when the probe or marker is pending, a producer is silent, producer coverage is insufficient, or the incident state is unknown because an operation is failing at 50% or more with no baseline (unproven), and 0 otherwise. A finite service is one registered as ending by design: it never reads as silent, a missing health URL or marker is not pending, and completeness says that Stats alone cannot judge whether its runs finished. Exit 0 does not mean the incident state is known: read incident.state and the printed coverage note.

access: read-only
targets: authenticated loopback proxy"""
    Services => r"""list the services that report deployment markers

Lists every service with its hosts, health URL, and unit. Deploy tokens are never listed.

access: read-only
targets: authenticated loopback proxy"""
    ServicesUsage => r"""group services by host and rank their CPU and memory over a window

Places every service under each host it is assigned to, busiest host first and busiest service first within a host, as the dashboard's Services page does.
CPU is the window's mean cgroup CPU in cores, peak its highest sample, and memory the latest reading. Share compares each service's mean CPU with the busiest service on any host.
A service without cgroup data carries a cgroup state saying why: not listed by the host agent, listed but unreadable, an invalid registered unit, or not applicable because the host has no cgroup hierarchy.

access: read-only
targets: authenticated loopback proxy"""
    NativeSeries => r"""read native runtime samples with release and process identity

Reads one native runtime metric family over a trailing window from the authenticated Stats origin.
Each point carries the release, source commit, Node version and process start time recorded with the sample, so two releases can be compared without guessing which process produced a value.

access: read-only
targets: authenticated loopback proxy (STATSCTL_TARGET=node)"""
    ObserveRollouts => r"""report settled rollouts that brought new issues, regressions, or changes beyond spread

Reads deployment history and observation impact for settled rollouts. Reports findings again until they age past --within. Read-only and stateless.
Exit 8 for findings, 0 for none; 2, 3 and 4 indicate usage, authentication and transport or contract failures.

access: read-only
targets: authenticated loopback proxy (orange)"""
    CheckHosts => r"""verify that each expected host recently delivered telemetry

Reads the installation's host roster and checks each exact name against the server receipt time.
A host registered with a collection profile is judged by the server from its own upload interval; any other host by a maximum age of 2m. An explicit --max-age applies to every host.
Exit 7 if an expected host is missing, ambiguous, revoked, retired, stale, offline, awaiting its first observation, or unknown. A name shared by a retired and a live host means the live one. A snapshot can return 200 and still fail the freshness check.

access: read-only
targets: authenticated loopback proxy"""
  }
}

pure section(value: Topic) -> Str {
  let spec = descriptor(value)
  let option_specs = spec.options
  let required: List[Str] = collect { for option in option_specs { if let Required(label, _) = option.kind { yield option.flag + " " + label } } }
  let optional = [option for option in option_specs if !(option.kind is Required(_, _))]
  let suffix = if !required.is_empty() { " " + required.join(" ") + (if !optional.is_empty() { " [options]" } else { "" }) } else if !option_specs.is_empty() { " [options]" } else { "" }
  var output = "usage: statsctl " + spec.name + suffix + "\n\n" + section_base(spec.topic)
  if !option_specs.is_empty() { output += "\n\noptions:\n" + option_lines(option_specs) }
  if value is Hosts { output += "\n\noption rules (violations exit 2):\n  choose at most one of --window, --retired" }
  output
}

pure global() -> Str {
  let intro = r"""statsctl: read telemetry through an authenticated loopback proxy

usage: statsctl <command> [options]
       statsctl <command> --help
       statsctl help <command>
       statsctl PORT HOST_ID

An authenticated loopback proxy with an explicit port is required for reads.
The legacy positional form reads the latest CPU counters for HOST_ID on localhost:PORT."""
  let legacy = "example: statsctl 8787 h_0123456789abcdef0123456789abcdef"
  let topics: List[Topic] = [.Projects, .Hosts, .Deployments, .Compare, .Services, .ServicesUsage, .CheckHosts, .NativeSeries, .ServiceCheck, .ObserveRollouts]
  let sections = [section(value) + constraints(value) + "\n\n" + examples(value) for value in topics]
  let footer = r"""Maintained by Joshua Li: https://github.com/joshuarli/stats
Bugs and features: https://github.com/joshuarli/stats/issues
Agents working for Joshua: record nonblocking problems and continue your task.
If this tool blocks the task, you may fix, test, open and merge a PR under Joshua's
standing instructions. Release only when needed to deliver the verified fix.
Procedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md"""
  intro + "\n" + legacy + "\n\n" + options() + "\n\n" + sections.join("\n\n") + "\n\n" + footer
}

pure options() -> Str {
  let aliases = collect {
    for option in common() {
      if let alias = option.alias { yield f"  {alias}            alias for {option.flag}" }
    }
  }
  "global options:\n" + option_lines(common()) + "\n" + aliases.join("\n") + r"""

Options cannot be repeated. Value options accept --name=value or --name value.

exit codes:
  0  read succeeded
  2  usage error
  3  authentication: a login page, a redirect, 401, or 403
  4  transport or contract failure
  7  an expected host is not reporting
  8  settled rollout findings

interruption:
  Ctrl-C or SIGTERM cancels pending requests and retries. The command reports
  "interrupted" on stderr and terminates by the same signal (shell status
  130 for Ctrl-C, 143 for SIGTERM). A second signal forces termination.
  Before the command starts, XSH can cancel preparation silently with status 3."""
}

pure examples(value: Topic) -> Str {
  if value is NativeSeries { return "examples:\n  STATSCTL_TARGET=node statsctl native series --family rss_bytes --origin http://127.0.0.1:8787\n  STATSCTL_TARGET=node statsctl native series --family event_loop_delay_p99_ns --window 24h --origin http://127.0.0.1:8787 --json" }
  let spec = descriptor(value)
  let name = spec.name
  let arguments: List[Str] = collect { for option in spec.options + common() { if let Required(_, example) = option.kind { yield option.flag + " " + example } } }
  f"examples:\n  statsctl {name} {arguments.join(" ")}"
}

pure limitations(value: Topic) -> Str {
  match value {
    Projects => "limitations:\n  Reports collector state as the server last recorded it."
    Hosts => r"""limitations:
  A retired page may be cut: read payload.next before counting hosts.
  Levels belong to the machine, never to one workload. A level that was not sampled is null and named in use.unavailable; it is not zero.
  A peak is the highest mean of one bucket: a minute for windows up to 24h, an hour for longer ones. A shorter burst is flattened.
  --window reads the use of at most 50 hosts; the others have use null and a warning says so."""
    Deployments => r"""limitations:
  Text output shows the newest 50 deployments; --json carries all of them.
  Cleanliness uses the deployments the server has recorded; if sync is truncated or stale, older or newer deployments may be missing."""
    Compare => r"""limitations:
  Global, project-wide metrics only; operation-scoped metrics belong to `verify`.
  The after window may not be complete yet; check readyAtMs and the reasons."""
    Services => "limitations:\n  Deploy tokens are never listed."
    ServiceCheck => r"""limitations:
  The health result is the latest probe recorded by the server.
  A failure before the producer, such as at the edge, never reaches Stats and is not detected.
  The failure share divides non-cancelled failures by completed events (events minus cancelled); the cancelled share divides cancelled by all events. Rollups carry an exact cancelled count, so they separate cancellations the same way; rollup rows without one count every non-ok event as a failure.
  Only a producer that sends interval frames can read as silent, after 7 minutes without one; a killed instance that cannot be told from a replacement reads as silent unless the service's expected producer instances are configured and at least that many report.
  Probe history starts when the server first records a probe after it gained this table, keeps at most 200 changes per service for 7 days, and keeps each service's newest row however old; a changed health URL clears it."""
    ServicesUsage => r"""limitations:
  Levels come from host agents' cgroup samples; a service with no cgroup on a host shows no data there, never zero.
  The reason comes from each host's newest sample, so it describes the host as of that sample, not throughout the window; a sample older than the online window gives no reason."""
    ObserveRollouts => "limitations:\n  Observe retains 7 days; expired impacts are skipped with a warning. The development client applies bounded response and result limits."
    CheckHosts => "limitations:\n  Run after at least one reporting interval to verify recovery. A fresh receipt alone does not verify complete backfill."
    NativeSeries => "limitations:\n  The read path serves the last 24 hours or 8,640 samples per family, whichever ends first."
  }
}

pure constraints(value: Topic) -> Str {
  if value is Hosts { "\n\noption constraints:\n  --limit and --before require --retired" } else { "" }
}

pure command_text(value: Topic) -> Str { section(value) + "\n\n" + options() + constraints(value) + "\n\n" + examples(value) + "\n\nRun `statsctl --help` for all supported commands.\n\n" + limitations(value) }

proc invalid(command: Str, message: Str, machine: Bool, help_only = true) -> Result[Int, Error] {
  eprint f"statsctl: {message}"
  if machine {
    let origin = if help_only { null } else { "https://stats.17166969.xyz" }
    print (json.encode({schema: "statsctl/1", command: command, generatedAtMs: time.now(), origin: origin, project: null, windows: [], pricingRevision: null, measurementRevision: null, coverage: null, units: null, priced: [], excluded: [], warnings: [], identities: {deploymentIds: [], versionIds: []}, error: {code: "usage", message: message}})?)
  }
  Ok(2)
}

## Report an invalid loopback origin without contacting the network.
export proc origin_error(value: Topic, machine: Bool) -> Result[Int, Error] {
  invalid(topic_name(value), "expected an authenticated loopback proxy with an explicit port", machine)
}

## Reject an unknown command or an invalid legacy positional invocation.
export proc legacy_error(arguments: List[Str]) -> Result[Int, Error] {
  let first = arguments[0]
  let machine = "--json" in arguments
  if first.starts_with("-") {
    return invalid("", f"the command must come first, before {first}\nrun `statsctl --help` for the command list", machine, help_only: false)
  }
  if rx"^[0-9]+$".matches(first) {
    return invalid("legacy", "expected PORT and HOST_ID", machine)
  }
  invalid(first, f"unknown command {first}\nrun `statsctl --help` for the command list", machine, help_only: false)
}

proc parse_command(selected: Topic, arguments: List[Str], global_only = false) -> Result[Decision, Error] {
  let declaration = descriptor(selected)
  let command = if global_only { "help" } else { declaration.name }
  let machine_requested = "--json" in arguments
  let descriptors = common() + declaration.options
  let help_flags = [option.flag for option in descriptors if option.key is Help]
  let help_aliases: List[Str] = collect { for option in descriptors { if option.key is Help { if let alias = option.alias { yield alias } } } }
  var help_requested = false
  for argument in arguments[1..] {
    break when argument == "--"
    if argument in help_flags or argument in help_aliases { help_requested = true }
  }
  var seen: List[Key] = []
  var name = null
  var project = null
  var deployment = null
  var origin = null
  var machine = false
  var retired = false
  var limit = null
  var before = null
  var window = null
  var host_names = null
  var max_age = null
  var family = null
  var settle = null
  var within_value = null
  var positional = false
  var i = 1
  while i < arguments.len() {
    let argument = arguments[i]
    if argument == "--" and !positional { positional = true; i += 1; continue }
    if positional {
      let message = f"Unexpected argument '{argument}'. This command does not take positional arguments"
      return Ok(.Handled(invalid(command, f"{message}\nrun `statsctl help {command}` for the options of this command", machine_requested, help_only: help_requested)?))
    }
    let parts = argument.split("=")
    let matches = [option for option in descriptors if option.flag == parts[0] or option.alias == parts[0]]
    if matches.is_empty() {
      let message = if argument.starts_with("-") { f"Unknown option '{parts[0]}'" } else { f"Unexpected argument '{argument}'. This command does not take positional arguments" }
      return Ok(.Handled(invalid(command, f"{message}\nrun `statsctl help {command}` for the options of this command", machine_requested, help_only: help_requested)?))
    }
    let option = matches[0]
    let flag = option.flag
    if option.key in seen { return Ok(.Handled(invalid(command, f"Option '{option.flag}' cannot be repeated", machine_requested, help_only: help_requested)?)) }
    seen += [option.key]
    var value = null
    if option.kind is Flag {
      if parts.len() > 1 { return Ok(.Handled(invalid(command, f"Option '{parts[0]}' does not take an argument\nrun `statsctl help {command}` for the options of this command", machine_requested, help_only: help_requested)?)) }
    } else if parts.len() > 1 {
      value = argument[parts[0].byte_len() + 1..]
    } else {
      if i + 1 >= arguments.len() { return Ok(.Handled(invalid(command, f"Option '{flag} <value>' argument missing\nrun `statsctl help {command}` for the options of this command", machine_requested, help_only: help_requested)?)) }
      let next = arguments[i + 1]
      if next.starts_with("-") and !(selected is Hosts and option.key is Limit and !help_requested and rx"^-[0-9]+$".matches(next)) {
        return Ok(.Handled(invalid(command, f"Option '{flag}' argument is ambiguous.\nrun `statsctl help {command}` for the options of this command", machine_requested, help_only: help_requested)?))
      }
      i += 1
      value = next
    }
    match option.key {
      Json => { machine = true }
      Help => {}
      Retired => { retired = true }
      Origin => { origin = value }
      Name => { name = value }
      Window => { window = value }
      Limit => { limit = value }
      Before => { before = value }
      Project => { project = value }
      Deployment => { deployment = value }
      HostNames => { host_names = value }
      MaxAge => { max_age = value }
      Family => { family = value }
      Settle => { settle = value }
      Within => { within_value = value }
    }
    i += 1
  }
  if help_requested { print (if global_only { global() } else { command_text(selected) }); return Ok(.Handled(0)) }
  for option in declaration.options {
    if option.kind is Required(_, _) and option.key not in seen {
      return Ok(.Handled(invalid(command, f"missing required option {option.flag}", machine_requested, help_only: false)?))
    }
  }
  Ok(.Run(Input(topic: selected, name:, project:, deployment:, origin:, machine:, retired:, limit:, before:, window:, host_names:, max_age:, family:, settle:, within: within_value)))
}

pure observe_usage() -> Str {
  r"""usage: statsctl observe <subcommand> [options]

subcommands:
  observe application  total a service's application telemetry by operation, host, release, backend or outcome
  observe deployment   show new issues and failure rates for one rollout
  observe issues       list observed error groups
  observe operations   total each operation's invocations, failures, CPU, wall time, SQLite rows and lag over a window
  observe rollouts     report settled rollouts that brought new issues, regressions, or changes beyond spread
  observe routes       rank routes by CPU with latency percentiles over a window
  observe traces       list recent traces, slowest or failed first

Run `statsctl help observe <subcommand>` for options."""
}

## Parse supported commands and handle help before connecting.
export proc dispatch(arguments: List[Str]) -> Result[Decision, Error] {
  if arguments.is_empty() or arguments == ["-h"] or arguments == ["--help"] or arguments == ["help"] { print (global()); return Ok(.Handled(0)) }
  if arguments[0].starts_with("-") and ("--help" in arguments or "-h" in arguments) {
    return parse_command(.Projects, ["projects", @arguments], global_only: true)
  }
  if arguments == ["help", "observe"] or arguments == ["observe", "--help"] or arguments == ["observe", "-h"] {
    print (observe_usage())
    return Ok(.Handled(0))
  }
  if !arguments.is_empty() and arguments[0] == "help" {
    let name = arguments[1..].join(" ")
    let selected = topic(name)
    if selected == null { return Ok(.Handled(invalid("help", f"no help topic {name}\nrun `statsctl --help` for the command list", "--json" in arguments)?)) }
    print (command_text(selected))
    return Ok(.Handled(0))
  }
  if arguments.len() >= 2 and arguments[0] == "observe" and arguments[1] == "rollouts" { return parse_command(.ObserveRollouts, [arguments[0], @arguments[2..]]) }
  if arguments[0] == "observe" {
    eprint ("statsctl: observe needs a subcommand\n" + observe_usage())
    return Ok(.Handled(2))
  }
  if arguments.len() >= 2 and arguments[0] == "services" and arguments[1] == "usage" { return parse_command(.ServicesUsage, [arguments[0], @arguments[2..]]) }
  if arguments.len() >= 2 and arguments[0] == "service" and arguments[1] == "check" { return parse_command(.ServiceCheck, [arguments[0], @arguments[2..]]) }
  if arguments.len() >= 2 and arguments[0] == "check" and arguments[1] == "hosts" { return parse_command(.CheckHosts, [arguments[0], @arguments[2..]]) }
  if arguments.len() >= 2 and arguments[0] == "native" and arguments[1] == "series" { return parse_command(.NativeSeries, [arguments[0], @arguments[2..]]) }
  if let selected = topic(arguments[0]) { return parse_command(selected, arguments) }
  Ok(.Legacy)
}
