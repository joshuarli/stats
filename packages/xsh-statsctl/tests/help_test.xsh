##! Help output, offline behaviour and reference registry coverage.
use commands

type CliResult = {stdout: Str, stderr: Str, code: Int}

proc invoke(arguments: List[Str]) -> Result[CliResult, Error] {
  let result = process.capture(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @arguments]))?
  Ok(CliResult(stdout: result.stdout as Str, stderr: result.stderr as Str, code: result.status.exit_code()?))
}

proc golden(name: Str) -> Result[Str, Error] {
  fp"tests/goldens/{name}".read_text()
}

test top_and_workflow_help_match_recorded_goldens {
  let top = golden("top_help.txt")?
  let workflow = golden("workflow.txt")?
  for arguments in [["--help"], ["-h"], ["help"]] {
    let invoked = invoke(arguments)?
    assert invoked.code == 0 and invoked.stderr == ""
    assert invoked.stdout == top
  }
  let invoked = invoke(["help", "workflow"])?
  assert invoked.code == 0 and invoked.stderr == ""
  assert invoked.stdout == workflow
  for needle in ["services usage", "service check --service", "deploy mark --service", "service deployments --service", "verify --service", "--policy", "check hosts --hosts", "insufficient-data", "insufficient-coverage", "confounded", "inconclusive"] {
    assert needle in invoked.stdout
  }
  assert !rx"coming soon|not yet|TODO".matches(invoked.stdout)
}

test every_command_help_matches_recorded_golden {
  for spec in commands.all() {
    let slug = spec.name.replace(" ", with: "_")
    let expected = golden(f"help/{slug}.txt")?
    let words = spec.name.split(" ")
    let invoked = invoke(["help", @words])?
    assert invoked.code == 0 and invoked.stderr == ""
    assert invoked.stdout == expected
    let flag_run = invoke([@words, "--help"])?
    assert flag_run.code == 0 and flag_run.stderr == ""
    assert flag_run.stdout == expected
  }
  for group in ["observe", "backup"] {
    let expected = golden(f"group_{group}.txt")?
    for arguments in [["help", group], [group, "--help"]] {
      let invoked = invoke(arguments)?
      assert invoked.code == 0 and invoked.stderr == ""
      assert invoked.stdout == expected
    }
  }
}

test help_paths_work_offline_without_a_socket {
  let listener = net.listen("127.0.0.1", 0)?
  var paths: List[List[Str]] = [["--help"], ["-h"], ["help"], ["help", "workflow"], ["observe", "--help"], ["help", "observe"]]
  for spec in commands.all() {
    let words = spec.name.split(" ")
    paths += [[@words, "--help"]]
    paths += [["help", @words]]
  }
  for path in paths {
    let invoked = invoke(path)?
    assert invoked.code == 0 and invoked.stdout.byte_len() > 100 and invoked.stderr == ""
  }
  assert listener.accept(timeout: 20ms) is Err(.Timeout)
}

test help_states_what_an_agent_needs {
  let top = (invoke(["--help"])?).stdout
  for spec in commands.all() { assert spec.name in top }
  for needle in ["sends no credential", "half-open", "UTC", "NO_COLOR", "exit codes", "[mutation]"] { assert needle in top }
  let mark = (invoke(["deploy", "mark", "--help"])?).stdout
  assert "access: MUTATION" in mark
  let verify = (invoke(["verify", "--help"])?).stdout
  assert "--window SPAN" in verify and "access: read-only" in verify
}

test usage_errors_match_the_reference_contract {
  for item in [
    {arguments: ["services", "--bogus"], message: "Unknown option '--bogus'"},
    {arguments: ["services", "extra"], message: "Unexpected argument 'extra'"},
    {arguments: ["nosuch"], message: "unknown command nosuch"},
    {arguments: ["observe"], message: "observe needs a subcommand"},
    {arguments: ["--json"], message: "the command must come first, before --json"},
    {arguments: ["service", "inspect"], message: "missing required option --service"},
    {arguments: ["service", "inspect", "--service", "Bad Name"], message: "--service must be a service name such as stats-node"},
    {arguments: ["verify", "--service", "web"], message: "missing required option --deployment"},
    {arguments: ["check", "hosts"], message: "missing required option --hosts"},
    {arguments: ["services", "--origin", "http://example.com"], message: "origin must be https, or http on loopback or the tailnet"},
    {arguments: ["services", "--origin", "not a url"], message: "origin is not a URL: not a url"},
    {arguments: ["help", "unknown"], message: "no help topic unknown"},
    {arguments: ["help", "hosts", "extra"], message: "no help topic hosts extra"},
    {arguments: ["hosts", "--retired", "--window", "1h"], message: "--window and --retired cannot be used together"},
    {arguments: ["observe", "application", "--service", "web", "--from", "1"], message: "--from and --to must be given together"},
  ] {
    let arguments = item.arguments
    let invoked = invoke(arguments)?
    let joined = arguments.join(" ")
    assert invoked.code == 2, joined
    assert item.message in invoked.stderr, f"{joined}: {invoked.stderr}"
  }
  let machine = invoke(["services", "--bogus", "--json"])?
  assert machine.code == 2
  let envelope = json.decode(machine.stdout)?.require(Map[Any])?
  assert envelope.get("schema")?.require(Str)? == "statsctl/1"
  assert envelope.get("command")?.require(Str)? == "services"
  assert envelope.get("origin")?.require(Str)? == "https://stats.17166969.xyz"
  let failure = envelope.get("error")?.require(Map[Any])?
  assert failure.get("code")?.require(Str)? == "usage"
  assert "bogus" in (failure.get("message")?.require(Str)? ?? "")
}

test repeated_options_reject_before_connecting {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for arguments in [
    ["services", "--origin", origin, "--origin", origin],
    ["hosts", "--help", "-h", "--origin", origin],
    ["services", "--json", "--json", "--origin", origin],
  ] {
    let invoked = invoke(arguments)?
    assert invoked.code == 2
    assert "repeat" in invoked.stderr
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
  }
}

test every_reference_registry_command_is_dispatched {
  let directory = p"../../cloudflare/src/cli/commands"
  var names: List[Str] = []
  let entries = fs.children(directory)? |> collect()
  for entry in entries {
    if !entry.name.ends_with(".ts") or entry.name == "index.ts" { continue }
    let content = entry.path.read_text()?
    var pending = false
    for line in content.split("\n") {
      if "defineCommand" in line and !line.trim().starts_with("import") { pending = true; continue }
      if pending {
        let marker = "name: \""
        if let at = line.find(marker) {
          let rest = line[at + marker.byte_len()..]
          if let end = rest.find("\"") { names += [rest[..end]]; pending = false }
        }
      }
    }
  }
  assert names.len() == 23, f"{names.len()}"
  let top = (invoke(["--help"])?).stdout
  let app_source = p"app.xsh".read_text()?
  for name in names {
    assert name in top, name
    let help_run = invoke(["help", @name.split(" ")])?
    assert help_run.code == 0, name
    let needle = "if name == \"" + name + "\""
    assert needle in app_source, f"{name} is not dispatched"
  }
}
