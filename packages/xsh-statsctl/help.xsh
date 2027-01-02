##! Command routing, option parsing and generated help from one declaration per command.
use commands
use display
use workflow

## Result of routing the command line: help text, a usage failure, or a parsed command.
export enum Decision { Handled(Str), Failure(Str), Run(Call) }
## Parsed command and its values or flags.
export type Call = {spec: commands.CommandSpec, values: Map[Str], flags: Map[Bool], json: Bool}
type Found = {spec: commands.CommandSpec, consumed: Int}

pure align(rows: List[List[Str]]) -> List[Str] {
  var widths = [0 for _ in rows[0]]
  for row in rows {
    for i in range(row.len()) {
      let count = display.width(row[i])
      if count > widths[i] { widths[i] = count }
    }
  }
  let result: List[Str] = collect {
    for row in rows {
      var line = ""
      for i in range(row.len() - 1) {
        line += row[i] + " ".repeat(widths[i] + 2 - display.width(row[i]))?
      }
      yield (line + row[-1]).trim_end()
    }
  }
  result
}

pure option_label(option: commands.OptionSpec) -> Str {
  if option.kind == "string" { f"--{option.name} {option.placeholder ?? ""}" } else { f"--{option.name}" }
}

pure option_line(option: commands.OptionSpec) -> List[Str] {
  let suffix = if option.kind == "string" {
    let notes: List[Str] = collect {
      if option.required { yield "required" }
      if let value = option.default { yield f"default {value}" }
    }
    notes.join(", ")
  } else { "" }
  ["  " + option_label(option), if suffix == "" { option.description } else { f"{option.description} ({suffix})" }]
}

pure option_block(heading: Str, options: List[commands.OptionSpec]) -> List[Str] {
  if options.is_empty() { return [] }
  let rows = align([option_line(option) for option in options])
  [heading, @rows, ""]
}

pure access_text(access: Str) -> Str {
  if access == "mutation" { "MUTATION, it changes remote state" } else { "read-only" }
}

pure exit_lines() -> List[Str] {
  [
    "exit codes:",
    "  0  read succeeded, or verification improved",
    "  2  usage error, or a deploy marker id already recorded with different content",
    "  3  authentication: a login page, a redirect, 401, or 403",
    "  4  transport or contract failure, or a command that is not implemented",
    "  5  verification is pending or has insufficient data, or service check found a pending probe or marker, a silent producer, insufficient producer coverage, or an unknown incident state caused by an unproven operation",
    "  6  verification is unchanged or confounded",
    "  7  verification regressed, or service check found health down or an ongoing incident",
    "  8  observe rollouts found settled rollouts with changes to look at"
  ]
}

pure credentials_lines() -> List[Str] {
  [
    "credentials:",
    "  Origin is --origin, else STATS_URL, else https://stats.17166969.xyz.",
    "  statsctl sends no credential. Stats is reachable only on the tailnet, and its gateway",
    "  (or tailscale serve) asserts the caller's tailnet identity. Redirects",
    "  are never followed.",
    "  `deploy mark` sends only its service deploy token."
  ]
}

pure top_help() -> Str {
  let rows: List[List[Str]] = collect {
    for spec in commands.all() {
      let prefix = if spec.access == "mutation" { "[mutation] " } else { "" }
      yield ["  " + spec.name, prefix + spec.summary]
    }
  }
  var lines: List[Str] = [
    "statsctl: query, price, and verify the stats telemetry origin",
    "",
    "usage: statsctl <command> [options]",
    "       statsctl <command> --help",
    "       statsctl help <command>",
    "       statsctl help workflow",
    "",
    "commands (all read-only unless marked):",
    @align(rows),
    ""
  ]
  lines += option_block("global options:", commands.global_options())
  lines += [
    "output:",
    "  Text for humans by default. --json prints exactly one statsctl/1 document on stdout,",
    "  for failures too (an error object replaces payload). Diagnostics go to stderr.",
    "  No colour or progress is printed when stdout is not a terminal or NO_COLOR is set.",
    "  Times are UTC; windows are half-open [fromMs, toMs); u64 values are decimal strings.",
    ""
  ]
  lines += credentials_lines()
  lines += [""]
  lines += exit_lines()
  lines += ["", "Run `statsctl help workflow` for copy-pastable recipes."]
  lines.join("\n")
}

pure command_help(spec: commands.CommandSpec) -> Str {
  let required: List[Str] = collect {
    for option in spec.options {
      if option.kind == "string" and option.required { yield option_label(option) }
    }
  }
  let optional = [option for option in spec.options if !(option.kind == "string" and option.required)]
  var parts: List[Str] = ["statsctl", spec.name]
  parts += required
  if !optional.is_empty() { parts += ["[options]"] }
  var lines: List[Str] = ["usage: " + parts.join(" "), "", spec.summary, ""]
  lines += spec.description
  lines += ["", "access: " + access_text(spec.access), ""]
  lines += option_block("options:", spec.options)
  var rules: List[Str] = collect {
    for group in spec.exclusive {
      yield "  choose at most one of " + [f"--{name}" for name in group].join(", ")
    }
    for group in spec.together {
      yield "  " + [f"--{name}" for name in group].join(" and ") + " go together"
    }
  }
  if !rules.is_empty() { lines += ["option rules (violations exit 2):", @rules, ""] }
  lines += option_block("global options:", commands.global_options())
  lines += ["examples:"]
  for example in spec.examples { lines += ["  " + example] }
  lines += ["", "limitations:"]
  for limit in spec.limitations { lines += ["  " + limit] }
  lines += [""]
  lines += credentials_lines()
  lines += [""]
  lines += exit_lines()
  lines.join("\n")
}

pure group_help(word: Str, group: List[commands.CommandSpec]) -> Str {
  let rows: List[List[Str]] = [["  " + spec.name, spec.summary] for spec in group]
  var lines: List[Str] = [f"usage: statsctl {word} <subcommand> [options]", "", "subcommands:", @align(rows), "", f"Run `statsctl help {word} <subcommand>` for options."]
  lines.join("\n")
}

pure find(name: Str) -> commands.CommandSpec? {
  for spec in commands.all() { if spec.name == name { return spec } }
  null
}

pure subcommands_of(word: Str) -> List[commands.CommandSpec] {
  [spec for spec in commands.all() if spec.name.starts_with(word + " ")]
}

pure resolve(words: List[Str]) -> Found? {
  for length in [3, 2, 1] {
    if words.len() >= length {
      let name = words[..length].join(" ")
      if let spec = find(name) { return Found(spec:, consumed: length) }
    }
  }
  null
}

pure leading_words(arguments: List[Str]) -> List[Str] {
  var ending = arguments.len()
  for i in range(arguments.len()) {
    if arguments[i].starts_with("-") { ending = i; break }
  }
  arguments[..ending]
}

pure find_option(spec: commands.CommandSpec, token: Str) -> commands.OptionSpec? {
  for option in commands.global_options() + spec.options {
    if token == "--" + option.name { return option }
    if option.name == "help" and token == "-h" { return option }
  }
  null
}

proc parse_command(spec: commands.CommandSpec, rest: List[Str], json: Bool) -> Decision {
  var seen: List[Str] = []
  var values: Map[Str] = {}
  var flags: Map[Bool] = {}
  var positional = false
  var help_seen = false
  var i = 0
  while i < rest.len() {
    let argument = rest[i]
    if argument == "--" and !positional { positional = true; i += 1; continue }
    if positional {
      return .Failure(f"Unexpected argument '{argument}'. This command does not take positional arguments\nrun `statsctl help {spec.name}` for the options of this command")
    }
    let eq = argument.find("=")
    let head = if let at = eq { argument[..at] } else { argument }
    let inline: Str? = if let at = eq { argument[at + 1..] } else { null }
    let option = find_option(spec, head)
    if option == null {
      let message = if argument.starts_with("-") { f"Unknown option '{head}'" } else { f"Unexpected argument '{argument}'. This command does not take positional arguments" }
      return .Failure(f"{message}\nrun `statsctl help {spec.name}` for the options of this command")
    }
    let selected = option ?? commands.OptionSpec(name: "", kind: "boolean", placeholder: null, default: null, required: false, description: "")
    if selected.name in seen {
      return .Failure(f"Option '--{selected.name}' cannot be repeated\nrun `statsctl help {spec.name}` for the options of this command")
    }
    seen += [selected.name]
    var value: Str? = null
    if selected.kind == "boolean" {
      if inline != null {
        return .Failure(f"Option '--{selected.name}' does not take an argument\nrun `statsctl help {spec.name}` for the options of this command")
      }
    } else if inline != null {
      value = inline
    } else {
      if i + 1 >= rest.len() {
        return .Failure(f"Option '--{selected.name} <value>' argument missing\nrun `statsctl help {spec.name}` for the options of this command")
      }
      let next = rest[i + 1]
      if next.starts_with("-") and !(spec.name == "hosts" and selected.name == "limit" and !help_seen and rx"^-[0-9]+$".matches(next)) {
        return .Failure(f"Option '--{selected.name}' argument is ambiguous.\nrun `statsctl help {spec.name}` for the options of this command")
      }
      i += 1
      value = next
    }
    if selected.kind == "boolean" {
      flags = flags.set(selected.name, true)
      if selected.name == "help" { help_seen = true }
    } else {
      values = values.set(selected.name, value ?? "")
    }
    i += 1
  }
  if help_seen { return .Handled(command_help(spec)) }
  for option in spec.options {
    if option.kind == "string" and option.required and !(option.name in values) {
      return .Failure(f"missing required option --{option.name}")
    }
  }
  for group_names in spec.exclusive {
    let given = [name for name in group_names if (name in values) or (name in flags)]
    if given.len() > 1 {
      return .Failure([f"--{name}" for name in given].join(" and ") + " cannot be used together")
    }
  }
  for group_names in spec.together {
    let given = [name for name in group_names if (name in values) or (name in flags)]
    if !given.is_empty() and given.len() < group_names.len() {
      return .Failure([f"--{name}" for name in group_names].join(" and ") + " must be given together")
    }
  }
  .Run(Call(spec:, values:, flags:, json:))
}

pure help_failure_for_duplicate(arguments: List[Str]) -> Str? {
  var seen: List[Str] = []
  for i in range(1, arguments.len()) {
    let argument = arguments[i]
    if !argument.starts_with("-") { continue }
    let eq = argument.find("=")
    let head = if let at = eq { argument[..at] } else { argument }
    if head == "--" or head == "-h" { continue }
    if head in seen { return f"Option '{head}' cannot be repeated" }
    seen += [head]
  }
  null
}

## Route argv into help text, a usage failure, or one parsed command.
export proc dispatch(arguments: List[Str]) -> Decision {
  if arguments.is_empty() {
    return .Failure("no command given\nrun `statsctl --help` for the command list")
  }
  let first = arguments[0]
  if first == "--help" or first == "-h" {
    if let problem = help_failure_for_duplicate(arguments) { return .Failure(problem) }
    return .Handled(top_help())
  }
  if first == "help" {
    let words = arguments[1..]
    if words.is_empty() { return .Handled(top_help()) }
    if words == ["workflow"] { return .Handled(workflow.text()) }
    if let found = resolve(words) {
      if found.consumed == words.len() { return .Handled(command_help(found.spec)) }
    }
    let listed = subcommands_of(words[0])
    if !listed.is_empty() and words.len() == 1 { return .Handled(group_help(words[0], listed)) }
    return .Failure(f"no help topic {words.join(" ")}\nrun `statsctl --help` for the command list")
  }
  if first.starts_with("-") {
    return .Failure(f"the command must come first, before {first}\nrun `statsctl --help` for the command list")
  }
  let leading = leading_words(arguments)
  if let found = resolve(leading) {
    return parse_command(found.spec, arguments[found.consumed..], "--json" in arguments)
  }
  let listed = subcommands_of(first)
  if !listed.is_empty() {
    if ("--help" in arguments[1..] or "-h" in arguments[1..]) and leading.len() == 1 {
      return .Handled(group_help(first, listed))
    }
    return .Failure(f"{first} needs a subcommand\n" + group_help(first, listed))
  }
  .Failure(f"unknown command {first}\nrun `statsctl --help` for the command list")
}

## The command name a failure document carries for argv.
export pure failure_command(arguments: List[Str]) -> Str {
  let leading = leading_words(arguments)
  if let found = resolve(leading) { return found.spec.name }
  if leading.is_empty() { return "" }
  leading[0]
}
