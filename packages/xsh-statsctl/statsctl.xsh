##! Read project and CPU data through a local authenticated Stats proxy.
use check_hosts
use compare
use discovery
use help
use native_series
use rollout

enum StatsTarget: Str { Orange = "orange", Node = "node" }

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

let decision = help.dispatch(args)?
if let .Handled(status) = decision { exit status }

if let .Run(input) = decision {
  let {name, project, machine, retired, limit, before, window, ..} = input
  let origin = input.origin ?? ""
  if !rx"^http://(127\.0\.0\.1|localhost):[1-9][0-9]{0,4}$".matches(origin) or (origin.split(":")[2].parse_int() ?? 0) > 65535 {
    exit help.origin_error(input.topic, machine)?
  }
  if input.topic is .ObserveRollouts {
    if let Ok(target) = e"STATSCTL_TARGET" {
      guard let selected_target = (if target == "" { "orange" } else { target }).require(StatsTarget) else { exit discovery.rollout_error(origin, machine, "usage", f"STATSCTL_TARGET must be orange or node, not {target}")? }
      if selected_target == .Node { exit discovery.rollout_error(origin, machine, "unsupported_on_target", f"observe rollouts is not available on the node target {origin}")? }
    }
    let observed = rollout.observed_services()
    if let selected = project {
      if selected not in observed { exit discovery.rollout_error(origin, machine, "not_observed", f"only {observed.join(", ")} are observed, not {selected}")? }
    }
    let settle = input.settle ?? rollout.DEFAULT_WINDOW.settle
    let within_value = input.within ?? rollout.DEFAULT_WINDOW.within
    for option in [{name: "settle", value: settle}, {name: "within", value: within_value}] {
      guard rx"^[1-9][0-9]{0,3}[mhd]$".matches(option.value) else {
        exit discovery.rollout_error(origin, machine, "usage", f"--{option.name} must be a number of minutes, hours, or days such as 90m, 3h, or 2d")?
      }
    }
    guard let span = rollout.window(settle, within_value, time.now()) else { exit discovery.rollout_error(origin, machine, "usage", "--settle must be shorter than --within")? }
    exit discovery.read(discovery.Request(origin, .Rollouts(project, span), machine))?
  }
  if input.topic is .Deployments {
    let selected = project ?? ""
    if !rx"^[a-z][a-z0-9-]{0,31}$".matches(selected) {
      exit discovery.deployment_usage(origin, machine, "--project must be a project id such as stats")?
    }
    exit discovery.read(discovery.Request(origin, .Deployments(selected), machine))?
  }
  if input.topic is .Compare {
    let selected = project ?? ""
    if !rx"^[a-z][a-z0-9-]{0,31}$".matches(selected) { exit discovery.compare_usage(origin, machine, "--project must be a project id such as stats")? }
    guard let span = compare.window_parse(window ?? "1h") else { exit discovery.compare_usage(origin, machine, "--window must be 1h, 6h, or 24h")? }
    let requested = input.deployment ?? ""
    if requested != "latest" and !rx"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$".matches(requested) {
      exit discovery.compare_usage(origin, machine, "--deployment must be a deployment id or latest")?
    }
    exit discovery.read(discovery.Request(origin, .Compare(selected, requested, span), machine))?
  }
  if input.topic is .Services { exit discovery.read(discovery.Request(origin, .Services, machine))? }
  if input.topic is .ServiceCheck {
    let selected = name ?? ""
    if !rx"^[a-z][a-z0-9-]{0,31}$".matches(selected) { exit discovery.service_check_usage(origin, machine, "--service must be a service name such as stats-node")? }
    exit discovery.read(discovery.Request(origin, .ServiceCheck(selected), machine))?
  }
  if input.topic is .NativeSeries {
    let raw_target = e"STATSCTL_TARGET" ?? ""
    guard let target = (if raw_target == "" { "orange" } else { raw_target }).require(StatsTarget) else {
      exit discovery.native_usage(origin, machine, f"STATSCTL_TARGET must be orange or node, not {raw_target}")?
    }
    if target == .Orange { exit discovery.native_wrong_target(origin, machine)? }
    let family = input.family ?? ""
    if family == "" { exit discovery.native_usage(origin, machine, "--family is required")? }
    let selected = native_series.parse_family(family)
    if selected == null { exit discovery.native_usage(origin, machine, f"unknown family {family}")? }
    let span = discovery.parse_window(window ?? "1h")
    if span == null { exit discovery.native_usage(origin, machine, "--window must be one of 1h, 6h, 24h, 7d, 30d")? }
    exit discovery.read(discovery.Request(origin, .NativeSeries(selected, span, time.now()), machine))?
  }
  if input.topic is .CheckHosts {
    let names = [host.trim() for host in (input.host_names ?? "").split(",")]
    if "" in names or (names |> unique-by . |> count()) != names.len() {
      exit discovery.check_usage(origin, machine, "--hosts must list distinct, nonempty names")?
    }
    var age: Int? = null
    if let raw = input.max_age {
      match check_hosts.duration(raw) {
        Ok(value) => { age = value }
        Err(check_hosts.CheckError.Invalid {message: message}) => { exit discovery.check_usage(origin, machine, message)? }
        Err(problem) => { eprint $problem.message; exit 2 }
      }
    }
    exit discovery.read(discovery.Request(origin, .CheckHosts(names, age), machine))?
  }
  if input.topic is .ServicesUsage {
    let span = discovery.parse_window(window ?? "1h")
    if span == null { exit discovery.services_usage_error(origin, machine, "--window must be one of 1h, 6h, 24h, 7d, 30d")? }
    exit discovery.read(discovery.Request(origin, .ServicesUsage(span), machine))?
  }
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
  let query: discovery.Query = if input.topic is .Projects { .Projects } else if retired { .Retired(name, limit_value, before) } else if let span = range { .Window(name, span) } else { .Hosts(name) }
  exit discovery.read(discovery.Request(origin, query, machine))?
}
if args.len() == 2 {
  let port = args[0].parse_int()
  if let Ok(value) = port {
    if value > 0 and value <= 65535 and rx"^h_[0-9a-f]{32}$".matches(args[1]) {
      latest(value, args[1])
      exit 0
    }
  }
}
exit help.legacy_error(args)?
