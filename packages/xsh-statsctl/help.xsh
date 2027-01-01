##! Offline help for the read-only commands available through a loopback proxy.

enum Topic { Projects, Hosts, Deployments, Services }

pure topic(value: Str) -> Topic? {
  match value { "projects" => .Projects, "hosts" => .Hosts, "deployments" => .Deployments, "services" => .Services, else => null }
}

pure topic_name(value: Topic) -> Str {
  match value { Projects => "projects", Hosts => "hosts", Deployments => "deployments", Services => "services" }
}

pure section(value: Topic) -> Str {
  match value {
    Projects => r"""usage: statsctl projects

list the projects the stats origin monitors

Lists every configured project with its Worker and the freshness of its analytics collector.
Start here to learn the project ids that other commands take as --project.

access: read-only
targets: authenticated loopback proxy"""
    Hosts => r"""usage: statsctl hosts [options]

list registered hosts with their states, profiles and use, or the retired ones

Lists every host that is not retired: id, name, state by the server's rules, collection profile, and the last receipt. Names can repeat; the id is the identity. A host in any state but reporting is missing telemetry.
With --window it adds what each machine did: CPU, memory, disk, filesystem and network levels as mean and peak over every stored rollup, how much of the window samples cover, and which levels reached constraintRule. Hosts retired within the window are included, because they were capacity for part of it.
With --retired it lists retired hosts instead, newest retirement first, with the time and reason. A retired host's history stays readable by its id until it expires.

access: read-only
targets: authenticated loopback proxy

options:
  --name NAME      only hosts with exactly this name
  --window SPAN    add each machine's use over a trailing window, one of 1h, 6h, 24h, 7d, 30d
  --retired        list retired hosts instead of live ones
  --limit N        with --retired, hosts per page from 1 to 500 (default: 100)
  --before CURSOR  with --retired, payload.next of the previous page

option rules (violations exit 2):
  choose at most one of --window, --retired"""
    Deployments => r"""usage: statsctl deployments --project ID

list a project's deployments with their version ids

Lists deployments from the server's recorded history, newest first, with versions, source, and sync state.
Each deployment carries, for the 1h, 6h, and 24h comparison windows, whether the windows around it are free of other deployments (clean), overlapped by others (overlap), or lack a known stable baseline (no-baseline).
Only clean windows can give a comparison that is not confounded by another release.

access: read-only
targets: authenticated loopback proxy

options:
  --project ID  project id from `statsctl projects` (required)"""
    Services => r"""usage: statsctl services

list the services that report deployment markers

Lists every service with its hosts, health URL, and unit. Deploy tokens are never listed.

access: read-only
targets: authenticated loopback proxy"""
  }
}

pure global() -> Str {
  r"""statsctl: read telemetry through an authenticated loopback proxy

usage: statsctl <command> [options]
       statsctl <command> --help
       statsctl help <command>

commands:
  projects     list the projects the stats origin monitors
  hosts        list registered hosts with their states, profiles and use, or the retired ones
  deployments  list a project's deployments with their version ids
  services     list the services that report deployment markers

An authenticated loopback proxy with an explicit port is required for reads."""
}

pure options() -> Str {
  r"""global options:
  --json        print one statsctl/1 JSON document on stdout
  --origin URL  authenticated loopback proxy with an explicit port (required)
  --help        print this help and exit; works offline

exit codes:
  0  read succeeded
  2  usage error
  3  authentication: a login page, a redirect, 401, or 403
  4  transport or contract failure"""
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
    Services => "limitations:\n  Deploy tokens are never listed."
  }
}

pure command_text(value: Topic) -> Str { section(value) + "\n\n" + options() + "\n\n" + limitations(value) }

proc invalid(command: Str, message: Str, machine: Bool) -> Result[Int, Error] {
  eprint f"statsctl: {message}"
  if machine {
    print (json.encode({schema: "statsctl/1", command: command, generatedAtMs: time.now(), origin: null, project: null, windows: [], pricingRevision: null, measurementRevision: null, coverage: null, units: null, priced: [], excluded: [], warnings: [], identities: {deploymentIds: [], versionIds: []}, error: {code: "usage", message: message}})?)
  }
  Ok(2)
}

pure takes_value(command: Topic, key: Str) -> Bool {
  key == "--origin" or (command is Hosts and key in ["--name", "--window", "--limit", "--before"]) or (command is Deployments and key == "--project")
}

proc command_help(selected: Topic, arguments: List[Str]) -> Result[Int, Error] {
  let command = topic_name(selected)
  let machine = "--json" in arguments
  var i = 1
  while i < arguments.len() {
    let argument = arguments[i]
    if argument in ["--help", "--json"] or (selected is Hosts and argument == "--retired") { i += 1; continue }
    let parts = argument.split("=")
    let key = parts[0]
    if (key in ["--help", "--json"] or (selected is Hosts and key == "--retired")) and parts.len() > 1 {
      return invalid(command, f"Option '{key}' does not take an argument\nrun `statsctl help {command}` for the options of this command", machine)
    } else if takes_value(selected, key) {
      if parts.len() == 1 {
        if i + 1 >= arguments.len() { return invalid(command, f"Option '{key} <value>' argument missing\nrun `statsctl help {command}` for the options of this command", machine) }
        if arguments[i + 1].starts_with("-") { return invalid(command, f"Option '{key}' argument is ambiguous.\nrun `statsctl help {command}` for the options of this command", machine) }
        i += 1
      }
    } else {
      let message = if argument.starts_with("-") { f"Unknown option '{key}'" } else { f"Unexpected argument '{argument}'. This command does not take positional arguments" }
      return invalid(command, f"{message}\nrun `statsctl help {command}` for the options of this command", machine)
    }
    i += 1
  }
  print (command_text(selected))
  Ok(0)
}

## Handle help requests before connecting; null leaves the existing command dispatcher in charge.
export proc dispatch(arguments: List[Str]) -> Result[Int?, Error] {
  if arguments == ["--help"] or arguments == ["help"] { print (global() + "\n\n" + options()); return Ok(0) }
  if !arguments.is_empty() and arguments[0] == "help" {
    let name = arguments[1..].join(" ")
    let selected = topic(name)
    if selected == null { return invalid("help", f"no help topic {name}\nrun `statsctl --help` for the command list", "--json" in arguments) }
    print (command_text(selected))
    return Ok(0)
  }
  if !arguments.is_empty() and "--help" in arguments {
    if let selected = topic(arguments[0]) { return command_help(selected, arguments) }
  }
  Ok(null)
}
