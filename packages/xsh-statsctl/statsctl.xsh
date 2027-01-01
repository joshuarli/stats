##! Read project and CPU data through a local authenticated Stats proxy.
use discovery
use help

type Counters = {user: Str, system: Str, idle: Str, total: Str}
type Sample = {atMs: Str, seq: Str, cpu: Counters}
type Latest = {sample: Sample}

on SIGINT [process, io, error] { interrupted("INT")? }
on SIGTERM [process, io, error] { interrupted("TERM")? }

proc interrupted(signal: Str) [process, io, error] {
  eprint "interrupted"
  process.set_signal_action(signal, "default")
  process.kill(process.current_pid()?, signal)
}

proc latest(port: Int, host: Str) [net, error, io] {
  guard port > 0 and port <= 65535 and rx"^h_[0-9a-f]{32}$".matches(host) else { fail "expected port and host ID" }
  guard let reply = net.request({
    url: f"http://localhost:{port}/api/v1/hosts/{host}/latest", method: "GET",
    timeout: 5s, redirects: 0, redirect_limit: "return", max_body_bytes: 1048576,
  }) else { fail "Stats request failed" }
  guard reply.status == 200 else { fail f"Stats returned HTTP {reply.status}" }
  guard let value = json.decode(reply.body.utf8() ?? "") else { fail "invalid latest sample" }
  guard let response = value.require(Latest) else { fail "missing CPU counters" }
  let {atMs, seq, cpu} = response.sample
  for field in [atMs, seq, cpu.user, cpu.system, cpu.idle, cpu.total] {
    guard rx"^(0|[1-9][0-9]{0,19})$".matches(field) else { fail "invalid sample counter" }
  }
  print f"{host} at_ms={atMs} seq={seq} CPU ticks user={cpu.user} system={cpu.system} idle={cpu.idle} total={cpu.total}"
}

if let status = help.dispatch(args)? { exit status }

if ! args.is_empty() and args[0] in ["projects", "hosts", "deployments", "services"] {
  var name: Str? = null
  var project: Str? = null
  var machine = false
  var origin = ""
  var retired = false
  var limit: Str? = null
  var before: Str? = null
  var window: Str? = null
  var i = 1
  while i < args.len() {
    if args[i] == "--json" and (!machine or args[0] in ["deployments", "services"]) {
      machine = true
    } else if args[0] == "deployments" and args[i].starts_with("--project=") {
      project = args[i][10..]
    } else if args[0] == "deployments" and args[i] == "--project" and i + 1 < args.len() and !args[i + 1].starts_with("--") {
      i = i + 1
      project = args[i]
    } else if args[0] == "hosts" and args[i] == "--name" and name == null and i + 1 < args.len() {
      i = i + 1
      name = args[i]
    } else if args[0] == "hosts" and args[i] == "--retired" and !retired {
      retired = true
    } else if args[0] == "hosts" and args[i] == "--limit" and limit == null and i + 1 < args.len() {
      i = i + 1
      limit = args[i]
    } else if args[0] == "hosts" and args[i] == "--before" and before == null and i + 1 < args.len() {
      i = i + 1
      before = args[i]
    } else if args[0] == "hosts" and args[i] == "--window" and window == null and i + 1 < args.len() {
      i = i + 1
      window = args[i]
    } else if args[0] in ["deployments", "services"] and args[i].starts_with("--origin=") {
      origin = args[i][9..]
    } else if args[i] == "--origin" and (origin == "" or args[0] in ["deployments", "services"]) and i + 1 < args.len() and (args[0] not in ["deployments", "services"] or !args[i + 1].starts_with("--")) {
      i = i + 1
      origin = args[i]
    } else {
      if args[0] == "services" {
        let message = if args[i] == "--origin" {
          if i + 1 < args.len() { "Option '--origin' argument is ambiguous." } else { "Option '--origin <value>' argument missing" }
        } else { f"Unknown option '{args[i]}'" }
        exit discovery.services_usage("--json" in args, message + "\nrun `statsctl help services` for the options of this command")?
      }
      if args[0] == "deployments" {
        let message = if args[i] in ["--project", "--origin"] {
          if i + 1 < args.len() { f"Option '{args[i]}' argument is ambiguous." } else { f"Option '{args[i]} <value>' argument missing" }
        } else { f"Unknown option '{args[i]}'" }
        exit discovery.deployment_usage("https://stats.17166969.xyz", "--json" in args, message + "\nrun `statsctl help deployments` for the options of this command")?
      }
      eprint "usage: statsctl (projects | hosts [--name NAME] [--retired [--limit N] [--before CURSOR]]) --origin http://localhost:PORT [--json]"
      exit 2
    }
    i = i + 1
  }
  if args[0] == "deployments" and project == null { exit discovery.deployment_usage("https://stats.17166969.xyz", machine, "missing required option --project")? }
  if !rx"^http://(127\.0\.0\.1|localhost):[1-9][0-9]{0,4}$".matches(origin) or (origin.split(":")[2].parse_int() ?? 0) > 65535 {
    eprint "expected an authenticated loopback proxy with an explicit port"
    exit 2
  }
  if args[0] == "deployments" {
    let selected = project ?? ""
    if !rx"^[a-z][a-z0-9-]{0,31}$".matches(selected) {
      exit discovery.deployment_usage(origin, machine, "--project must be a project id such as stats")?
    }
    exit discovery.read(discovery.Request(origin, .Deployments(selected), machine))?
  }
  if args[0] == "services" { exit discovery.read(discovery.Request(origin, .Services, machine))? }
  if !retired and (limit != null or before != null) {
    exit discovery.usage(origin, machine, "--limit and --before need --retired")?
  }
  if retired and window != null { exit discovery.usage(origin, machine, "--window and --retired cannot be used together")? }
  var range: discovery.WindowRange? = null
  if let value = window {
    range = discovery.parse_window(value)
    if range == null { exit discovery.usage(origin, machine, "--window must be one of 1h, 6h, 24h, 7d, 30d")? }
  }
  var limit_value: Int? = null
  if let value = limit {
    if !rx"^[0-9]{1,3}$".matches(value) or (value.parse_int() ?? 0) < 1 or (value.parse_int() ?? 0) > 500 {
      exit discovery.usage(origin, machine, "--limit must be from 1 to 500")?
    }
    limit_value = value as Int
  }
  let query: discovery.Query = if args[0] == "projects" { .Projects } else if retired { .Retired(name, limit_value, before) } else if let span = range { .Window(name, span) } else { .Hosts(name) }
  exit discovery.read(discovery.Request(origin, query, machine))?
}
if args.len() != 2 {
  eprint "usage: statsctl (projects | hosts [--name NAME] [--retired [--limit N] [--before CURSOR]]) --origin http://localhost:PORT [--json] | PORT HOST_ID"
  exit 2
}
latest(args[0] as Int, args[1])
