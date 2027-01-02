##! Main routing, output formatting and dispatch for the Stats CLI.
use admin
use backup_cmd
use check_hosts
use discovery
use help
use init_cmd
use native_series
use observe_cmd
use outcome
use remote
use release_cmd
use verify_cmd

pure base_envelope(command: Str, origin: Str, generated: Int) -> Map[Any] {
  {
    schema: "statsctl/1",
    command: command,
    generatedAtMs: generated,
    origin: origin,
    project: null,
    windows: [],
    pricingRevision: null,
    measurementRevision: null,
    coverage: null,
    units: null,
    priced: [],
    excluded: [],
    warnings: [],
    identities: {deploymentIds: [], versionIds: []},
  }
}

pure merge_meta(envelope: Map[Any], meta: Map[Any]) -> Map[Any] {
  var result = envelope
  for {key, value} in meta { result = result.set(key, value) }
  result
}

proc finish(command: Str, origin: Str, machine: Bool, generated: Int, exit_code: Int, code: Str, message: Str) -> Int {
  eprint f"statsctl: {message}"
  if machine {
    let document = base_envelope(command, origin, generated).set("error", {code: code, message: message})
    print (json.encode(document)?)
  }
  exit_code
}

proc colour_enabled(machine: Bool) -> Bool {
  if machine { return false }
  if !unix.isatty() { return false }
  if let Ok(value) = env.get("NO_COLOR") {
    if value != "" { return false }
  }
  if let Ok(value) = env.get("TERM") {
    if value == "dumb" { return false }
  }
  true
}

proc emit(outcome_value: outcome.Outcome, command: Str, origin: Str, generated: Int, machine: Bool) -> Result[Int, Error] {
  if outcome_value.printed { return Ok(outcome_value.exit) }
  if machine {
    let base = merge_meta(base_envelope(command, origin, generated), outcome_value.meta)
    let document = base.set("payload", outcome_value.payload)
    print (json.encode(document)?)
    return Ok(outcome_value.exit)
  }
  let colour = colour_enabled(machine)
  var lines = outcome_value.lines
  let joined = if colour and !lines.is_empty() {
    let first = "\x1b[1m" + lines[0] + "\x1b[22m"
    [first, @lines[1..]].join("\n")
  } else {
    lines.join("\n")
  }
  print $joined
  if let Ok(warnings) = outcome_value.meta.get("warnings") {
    if let Ok(rows) = warnings.require(List[Any]) {
      for row in rows {
        if let Ok(item) = row.require(Map[Any]) {
          if let Ok(code_value) = item.get("code") {
            if let Ok(code) = code_value.require(Str) {
              if let Ok(message_value) = item.get("message") {
                if let Ok(message) = message_value.require(Str) {
                  eprint f"statsctl: warning {code}: {message}"
                }
              }
            }
          }
        }
      }
    }
  }
  Ok(outcome_value.exit)
}

proc legacy_hosts(context: outcome.Context, machine: Bool) -> Result[Int, Error] {
  let retired = outcome.flag(context, "retired")
  let limit = outcome.option(context, "limit")
  let before = outcome.option(context, "before")
  let span = outcome.option(context, "window")
  let name = outcome.option(context, "name")
  if retired {
    if let value = limit {
      if !rx"^[0-9]{1,3}$".matches(value) or (value.parse_int() ?? 0) < 1 or (value.parse_int() ?? 0) > 500 {
        return Err(remote.usage("--limit must be from 1 to 500"))
      }
    }
    let parsed_limit: Int? = if let value = limit { (value.parse_int() ?? 0) } else { null }
    return discovery.read(discovery.Request(context.origin, .Retired(name, parsed_limit, before), machine))
  }
  if limit != null or before != null { return Err(remote.usage("--limit and --before need --retired")) }
  var range: discovery.WindowRange? = null
  if let value = span {
    range = discovery.parse_window(value)
    if range == null { return Err(remote.usage("--window must be one of 1h, 6h, 24h, 7d, 30d")) }
  }
  let query: discovery.Query = if let selected = range { .Window(name, selected) } else { .Hosts(name) }
  discovery.read(discovery.Request(context.origin, query, machine))
}

proc legacy_services_usage(context: outcome.Context, machine: Bool) -> Result[Int, Error] {
  let value = outcome.option(context, "window") ?? "1h"
  let span = discovery.parse_window(value)
  if span == null { return Err(remote.usage("--window must be one of 1h, 6h, 24h, 7d, 30d")) }
  discovery.read(discovery.Request(context.origin, .ServicesUsage(span ?? .Hour), machine))
}

proc legacy_service_check(context: outcome.Context, machine: Bool) -> Result[Int, Error] {
  let selected = outcome.option(context, "service") ?? ""
  if !rx"^[a-z][a-z0-9-]{0,31}$".matches(selected) {
    return Err(remote.usage("--service must be a service name such as stats-node"))
  }
  discovery.read(discovery.Request(context.origin, .ServiceCheck(selected), machine))
}

proc legacy_native_series(context: outcome.Context, machine: Bool) -> Result[Int, Error] {
  let family = outcome.option(context, "family") ?? ""
  if family == "" { return Err(remote.usage("--family is required")) }
  let selected = native_series.parse_family(family)
  if selected == null { return Err(remote.usage(f"unknown family {family}")) }
  let span = discovery.parse_window(outcome.option(context, "window") ?? "1h")
  if span == null { return Err(remote.usage("--window must be one of 1h, 6h, 24h, 7d, 30d")) }
  discovery.read(discovery.Request(context.origin, .NativeSeries(selected ?? .Rss, span ?? .Hour, context.now), machine))
}

proc legacy_check_hosts(context: outcome.Context, machine: Bool) -> Result[Int, Error] {
  let raw = outcome.option(context, "hosts") ?? ""
  let names = [host.trim() for host in raw.split(",")]
  if "" in names or (names |> unique-by . |> count()) != names.len() {
    return Err(remote.usage("--hosts must list distinct, nonempty names"))
  }
  var age: Int? = null
  if let value = outcome.option(context, "max-age") {
    match check_hosts.duration(value) {
      Ok(parsed) => { age = parsed }
      Err(check_hosts.CheckError.Invalid {message}) => { return Err(remote.usage(message)) }
      Err(problem) => { return Err(problem) }
    }
  }
  discovery.read(discovery.Request(context.origin, .CheckHosts(names, age), machine))
}

proc execute(context: outcome.Context, machine: Bool) -> Result[outcome.Outcome, Error] {
  let name = context.command
  if name == "hosts" {
    let status = legacy_hosts(context, machine)?
    return Ok(outcome.completed(status))
  }
  if name == "services" {
    let status = discovery.read(discovery.Request(context.origin, .Services, machine))?
    return Ok(outcome.completed(status))
  }
  if name == "services usage" {
    let status = legacy_services_usage(context, machine)?
    return Ok(outcome.completed(status))
  }
  if name == "service check" {
    let status = legacy_service_check(context, machine)?
    return Ok(outcome.completed(status))
  }
  if name == "native series" {
    let status = legacy_native_series(context, machine)?
    return Ok(outcome.completed(status))
  }
  if name == "check hosts" {
    let status = legacy_check_hosts(context, machine)?
    return Ok(outcome.completed(status))
  }
  if name == "init" { return init_cmd.execute(context) }
  if name == "host retire" { return admin.host_retire(context) }
  if name == "service deployments" { return admin.service_deployments(context) }
  if name == "service create" { return admin.service_create(context) }
  if name == "service update" { return admin.service_update(context) }
  if name == "service inspect" { return admin.service_inspect(context) }
  if name == "service token rotate" { return admin.service_token_rotate(context) }
  if name == "service token revoke" { return admin.service_token_revoke(context) }
  if name == "deploy mark" { return admin.deploy_mark(context) }
  if name == "observe application" { return observe_cmd.execute(context) }
  if name == "verify" { return verify_cmd.execute(context) }
  if name == "verify release" { return release_cmd.execute(context) }
  if name == "backup objects" { return backup_cmd.objects(context) }
  if name == "backup status" { return backup_cmd.status(context) }
  if name == "backup fence" { return backup_cmd.fence(context) }
  if name == "backup export" { return backup_cmd.export_command(context) }
  if name == "backup import" { return backup_cmd.import_command(context) }
  Err(remote.transport("not_implemented", f"{name} is not implemented"))
}

## Run the CLI for one argv and return its process exit code.
export proc run_cli(arguments: List[Str]) -> Result[Int, Error] {
  let machine = "--json" in arguments
  let generated = time.now()
  var current_origin = remote.DEFAULT_ORIGIN
  let routed = help.dispatch(arguments)
  match routed {
    help.Handled(text) => {
      print $text
      return Ok(0)
    }
    help.Failure(message) => {
      let command = help.failure_command(arguments)
      return Ok(finish(command, current_origin, machine, generated, 2, "usage", message))
    }
    help.Run(call) => {
      var flag_origin: Str? = null
      if let Ok(value) = call.values.get("origin") { flag_origin = value }
      match remote.resolve_origin(flag_origin) {
        Ok(value) => { current_origin = value }
        Err(problem) => {
          return Ok(handle_failure(problem, call.spec.name, current_origin, machine, generated))
        }
      }
      let context = outcome.Context(command: call.spec.name, origin: current_origin, now: generated, values: call.values, flags: call.flags)
      let executed = execute(context, machine)
      match executed {
        Ok(value) => {
          match emit(value, call.spec.name, current_origin, generated, machine) {
            Ok(status) => { return Ok(status) }
            Err(problem) => { return Ok(finish(call.spec.name, current_origin, machine, generated, 4, "internal", problem.message)) }
          }
        }
        Err(problem) => {
          return Ok(handle_failure(problem, call.spec.name, current_origin, machine, generated))
        }
      }
    }
  }
  Ok(0)
}

proc handle_failure(problem: Error, command: Str, origin: Str, machine: Bool, generated: Int) -> Int {
  match problem {
    remote.CliError.Failure {exit, code, message} => { finish(command, origin, machine, generated, exit, code, message) }
    else => { finish(command, origin, machine, generated, 4, "internal", problem.message) }
  }
}
