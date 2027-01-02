test command_help_matches_node_with_loopback_qualification {
  for name in ["projects", "hosts", "deployments", "services"] {
    for arguments in [["help", name], [name, "--help", "--origin", "http://127.0.0.1:1"], [name, "--json", "--help"]] {
      let actual = run.capture --text xsh statsctl.xsh -- @arguments
      let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @arguments
      assert actual.status.exit_code()? == reference.status.exit_code()?
      assert actual.status.ok and actual.stderr == reference.stderr
      let section = reference.stdout.split("\nglobal options:\n")[0]
      let expected = section.replace("targets: orange origin and Node origin; exits 2 with unsupported_on_target on another target", with: "targets: authenticated loopback proxy")
        .replace("targets: orange origin; exits 2 with unsupported_on_target on another target", with: "targets: authenticated loopback proxy")
        .replace(" Use the ids with `compare` and `verify`.", with: "")
      assert actual.stdout.split("\nglobal options:\n")[0] == expected
      if name in ["hosts", "deployments"] {
        let limits = reference.stdout.split("\nlimitations:\n")[1].split("\n\ncredentials:\n")[0]
        assert actual.stdout.split("\nlimitations:\n")[1].trim_end() == limits
      }
      assert "--origin URL  authenticated loopback proxy with an explicit port (required)" in actual.stdout
      assert "STATS_URL" not in actual.stdout
      assert "tailcf741.ts.net" not in actual.stdout
    }
  }
}

test check_hosts_help_and_options_use_the_shared_dispatcher {
  for arguments in [["help", "check", "hosts"], ["check", "hosts", "--help"]] {
    let actual = run.capture --text xsh statsctl.xsh -- @arguments
    let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @arguments
    let expected = reference.stdout.split("\nglobal options:\n")[0].replace("targets: orange origin and Node origin; exits 2 with unsupported_on_target on another target", with: "targets: authenticated loopback proxy")
    assert actual.status.ok and actual.stderr == ""
    assert actual.stdout.split("\nglobal options:\n")[0] == expected
    assert "Ctrl-C or SIGTERM cancels pending requests and retries" in actual.stdout
    assert "130 for Ctrl-C, 143 for SIGTERM" in actual.stdout
    assert "A second signal forces termination" in actual.stdout
  }
  let invalid = run.capture --text xsh statsctl.xsh -- check hosts --origin http://127.0.0.1:1 --hosts a --hosts b --json
  assert invalid.status.exit_code()? == 2
  assert "cannot be repeated" in invalid.stderr
}

test help_does_not_contact_the_proxy {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for name in ["projects", "hosts", "deployments", "services"] {
    let result = run.capture --text xsh statsctl.xsh -- $name --help --origin $origin
    assert result.status.ok and result.stderr == ""
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
  }
}

test unknown_help_topics_and_options_match_node {
  for arguments in [["help", "unknown"], ["help", "projects", "extra"], ["services", "--help", "--bad"], ["services", "--help", "--bad=value"], ["hosts", "--help", "--retired=x"], ["hosts", "--help", "--name"], ["hosts", "--window", "--retired", "--help"], ["services", "--help", "x"]] {
    let actual = run.capture --text xsh statsctl.xsh -- @arguments
    let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @arguments
    assert actual.status.exit_code()? == 2
    assert reference.status.exit_code()? == 2
    assert actual.stdout == reference.stdout
    assert actual.stderr == reference.stderr
  }
}

test global_help_lists_only_supported_commands {
  for arguments in [["help"], ["--help"]] {
    let output = run.capture --text xsh statsctl.xsh -- @arguments
    assert output.status.ok and output.stderr == ""
    for name in ["projects", "hosts", "deployments", "services"] { assert name in output.stdout }
    assert "authenticated loopback proxy" in output.stdout
    assert "backup export" not in output.stdout
    assert "deploy mark" not in output.stdout
  }
}

test help_json_errors_keep_node_error_fields {
  for arguments in [["help", "projects", "--json"], ["services", "--help", "--bad", "--json"]] {
    let actual = run.capture --text xsh statsctl.xsh -- @arguments
    let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @arguments
    assert actual.status.exit_code()? == 2 and reference.status.exit_code()? == 2
    assert actual.stderr == reference.stderr
    let got = json.decode(actual.stdout)?.require(Map[Any])?
    let expected = json.decode(reference.stdout)?.require(Map[Any])?
    assert json.encode(got.get("error")?)? == json.encode(expected.get("error")?)?
    assert got.get("command")?.require(Str)? == expected.get("command")?.require(Str)?
    assert got.get("origin")?.require(Any)? == null
  }
}

test global_help_documents_each_command_options_examples_and_legacy {
  for arguments in [[], ["-h"], ["--help"], ["--help", "--json"], ["--json", "-h"]] {
    let output = run.capture --text xsh statsctl.xsh -- @arguments
    assert output.status.ok and output.stderr == ""
    for text in ["usage: statsctl projects", "usage: statsctl hosts", "usage: statsctl deployments --project ID", "usage: statsctl services", "--name NAME", "--window SPAN", "--retired", "--limit N", "--before CURSOR", "--project ID", "statsctl projects --origin", "statsctl hosts --origin", "statsctl deployments --project stats --origin", "statsctl services --origin", "PORT HOST_ID"] { assert text in output.stdout }
    assert output.stdout.split("global options:").len() == 2
    assert output.stdout.split("global options:")[0].split("usage: statsctl projects").len() == 1
    assert "Maintained by Joshua Li: https://github.com/joshuarli/stats" in output.stdout
    assert "https://github.com/joshuarli/stats/issues" in output.stdout
  }
}

test option_names_are_unique_in_each_command {
  for name in ["projects", "hosts", "deployments", "services"] {
    let output = run.text xsh statsctl.xsh -- $name --help
    let blocks = output.split("\n\n")
    var seen = []
    for block in blocks {
      if block.starts_with("options:\n") or block.starts_with("global options:\n") {
        for line in block.split("\n")[1..] {
          let parts = line.fields()
          continue when parts.is_empty()
          let flag = parts[0]
          assert flag not in seen
          seen += [flag]
        }
      }
    }
  }
}

test duplicate_options_reject_before_connect_even_with_help {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for arguments in [["projects", "--origin", origin, "--origin", origin], ["services", "--origin", origin, "--origin=http://127.0.0.1:1"], ["deployments", "--project", "stats", "--project=stats", "--origin", origin], ["services", "--json", "--json", "--origin", origin], ["hosts", "--help", "-h", "--origin", origin], ["hosts", "--help", "--origin", origin, "--origin", origin], ["hosts", "--name", "a", "--name=b", "--origin", origin], ["--help", "--json", "--json"], ["-h", "--origin", origin, "--origin", origin]] {
    let output = run.capture --text xsh statsctl.xsh -- @arguments
    assert output.status.exit_code()? == 2
    assert "repeat" in output.stderr
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
    if "--json" in arguments {
      let envelope = json.decode(output.stdout)?.require(Map[Any])?
      assert envelope.get("error")?.require(Map[Any])?.get("code")?.require(Str)? == "usage"
    }
  }
}

test command_help_aliases_work_without_network {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for name in ["projects", "hosts", "deployments", "services"] {
    let short = run.capture --text xsh statsctl.xsh -- $name -h --origin $origin
    let long = run.capture --text xsh statsctl.xsh -- $name --help --origin $origin
    assert short.status.ok and short.stdout == long.stdout
    assert listener.accept(timeout: 20ms) is Err(.Timeout)
    assert "examples:" in short.stdout
  }
}

test invalid_origin_keeps_a_machine_usage_envelope {
  for arguments in [["services", "--json"], ["services", "--origin", "https://example.invalid", "--json"]] {
    let output = run.capture --text xsh statsctl.xsh -- @arguments
    assert output.status.exit_code()? == 2
    let envelope = json.decode(output.stdout)?.require(Map[Any])?
    assert envelope.get("command")?.require(Str)? == "services"
    assert envelope.get("error")?.require(Map[Any])?.get("code")?.require(Str)? == "usage"
    assert envelope.get("origin")?.require(Any)? == null
  }
}

test documented_examples_parse_and_reach_their_endpoint {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  for item in [{name: "projects", path: "/api/v1/projects", body: "[]"},
               {name: "hosts", path: "/api/v1/hosts", body: """{"hosts":[],"retiredHosts":0}"""},
               {name: "deployments", path: "/api/v1/projects/stats/deployments", body: """{"projectId":"stats","worker":"w","enabled":true,"sync":null,"versions":[],"deployments":[]}"""},
               {name: "services", path: "/api/v1/services", body: """{"services":[]}"""}] {
    let name = item.name
    let help_text = run.text xsh statsctl.xsh -- $name --help
    let examples = [line.trim() for line in help_text.split("\n") if line.starts_with("  statsctl ")]
    assert examples.len() == 1
    let words = examples[0].fields()
    assert words[0] == "statsctl"
    let arguments = [if word == "http://127.0.0.1:8787" { origin } else { word } for word in words[1..]]
    let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @arguments]), lifetime: 10s)?
    let connection = listener.accept(timeout: 5s)?
    var request = b""
    var head = net.parse_request_head(request)?
    while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
    assert head != null and head.target == item.path
    let body = item.body
    let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
    connection.send(bytes.from_text(response), timeout: 5s)
    connection.close()
    while let _ = child.read_stdout(65536, timeout: 5s)? {}
    while let _ = child.read_stderr(65536, timeout: 5s)? {}
    assert (wait child?).ok
  }
}

test equals_option_forms_match_node {
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let flag = f"--origin={origin}"
  for item in [
    {arguments: ["projects", flag, "--json"], path: "/api/v1/projects", body: "[]"},
    {arguments: ["hosts", flag, "--name=a=b", "--json"], path: "/api/v1/hosts", body: """{"hosts":[],"retiredHosts":0}"""},
    {arguments: ["hosts", flag, "--retired", "--limit=1", "--before=a=b", "--json"], path: "/api/v1/hosts/retired?limit=1&before=a%3Db", body: """{"hosts":[],"next":null}"""},
    {arguments: ["deployments", "--project=stats", flag, "--json"], path: "/api/v1/projects/stats/deployments", body: """{"projectId":"stats","worker":"w","enabled":true,"sync":null,"versions":[],"deployments":[]}"""},
    {arguments: ["services", flag, "--json"], path: "/api/v1/services", body: """{"services":[]}"""},
    {arguments: ["services", flag, "--json", "--"], path: "/api/v1/services", body: """{"services":[]}"""},
  ] {
    let options = item.arguments
    let commands = [process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", @options]), process.command_argv("node", ["node", "--experimental-strip-types", "../../cloudflare/src/cli/statsctl.ts", @options])]
    let outputs = collect {
      for command in commands {
        let child = process.spawn_duplex(command, lifetime: 10s)?
        let connection = listener.accept(timeout: 5s)?
        var request = b""
        var head = net.parse_request_head(request)?
        while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
        assert head != null and head.target == item.path
        let body = item.body
        let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
        connection.send(bytes.from_text(response), timeout: 5s)
        connection.close()
        var output = b""
        while let part = child.read_stdout(65536, timeout: 5s)? { output = bytes.concat([output, part]) }
        while let _ = child.read_stderr(65536, timeout: 5s)? {}
        assert (wait child?).ok
        yield json.encode(json.decode(output as Str)?.require(Map[Any])?.set("generatedAtMs", 0))?
      }
    }
    assert outputs[0] == outputs[1]
  }
}

test end_of_options_preserves_positional_errors {
  for arguments in [["services", "--", "--help"], ["services", "--origin", "http://127.0.0.1:1", "--", "--json"]] {
    let actual = run.capture --text xsh statsctl.xsh -- @arguments
    let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @arguments
    assert actual.status.exit_code()? == 2 and reference.status.exit_code()? == 2
    assert actual.stderr == reference.stderr
    if "--json" in arguments {
      let got = json.decode(actual.stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
      let expected = json.decode(reference.stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
      assert json.encode(got)? == json.encode(expected)?
    } else { assert actual.stdout == reference.stdout }
  }
}

test documented_legacy_example_reaches_latest_endpoint {
  let listener = net.listen("127.0.0.1", 0)?
  let text = run.text xsh statsctl.xsh -- --help
  let examples = [line for line in text.split("\n") if line.starts_with("example: statsctl ")]
  assert examples.len() == 1
  let words = examples[0].fields()
  assert words.len() == 4 and words[0] == "example:" and words[1] == "statsctl"
  let port = f"{listener.port}"
  let child = process.spawn_duplex(process.command_argv("xsh", ["xsh", "statsctl.xsh", "--", port, words[3]]), lifetime: 10s)?
  let connection = listener.accept(timeout: 5s)?
  var request = b""
  var head = net.parse_request_head(request)?
  while head == null { request = bytes.concat([request, connection.recv(4096, timeout: 5s)?]); head = net.parse_request_head(request)? }
  assert head != null and head.target == f"/api/v1/hosts/{words[3]}/latest"
  let body = """{"sample":{"atMs":"1","seq":"1","cpu":{"user":"1","system":"1","idle":"1","total":"3"}}}"""
  let response = f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n{body}"
  connection.send(bytes.from_text(response), timeout: 5s)
  connection.close()
  while let _ = child.read_stdout(65536, timeout: 5s)? {}
  while let _ = child.read_stderr(65536, timeout: 5s)? {}
  assert (wait child?).ok
}

test unknown_commands_match_node_and_invalid_legacy_is_usage {
  for arguments in [["unknown", "--json"], ["--wat", "--json"]] {
    let actual = run.capture --text xsh statsctl.xsh -- @arguments
    let reference = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @arguments
    assert actual.status.exit_code()? == 2 and reference.status.exit_code()? == 2
    assert actual.stderr == reference.stderr
    let got = json.decode(actual.stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
    let expected = json.decode(reference.stdout)?.require(Map[Any])?.set("generatedAtMs", 0)
    assert json.encode(got)? == json.encode(expected)?
  }
  for arguments in [["999999999999999999999999", "h_0123456789abcdef0123456789abcdef"], ["1", "bad-host"]] {
    let actual = run.capture --text xsh statsctl.xsh -- @arguments
    assert actual.status.exit_code()? == 2 and "expected PORT and HOST_ID" in actual.stderr
  }
}


test observe_help_lists_supported_subcommand {
  for flag in ["--help", "-h"] {
    let actual = run.capture --text xsh statsctl.xsh -- observe $flag
    assert actual.status.ok and actual.stderr == ""
    assert "observe rollouts" in actual.stdout
  }
  let detail = run.capture --text xsh statsctl.xsh -- observe rollouts --help
  assert detail.status.ok
  assert "minimum rollout age (default: 3h)" in detail.stdout
  assert "maximum rollout age (default: 24h)" in detail.stdout
}


test observe_group_usage_matches_node {
  for arguments in [["observe"], ["observe", "bogus"], ["help", "observe"], ["observe", "--help"]] {
    let actual = run.capture --text xsh statsctl.xsh -- @arguments
    let expected = run.capture --text node --experimental-strip-types ../../cloudflare/src/cli/statsctl.ts @arguments
    assert actual.status.exit_code()? == expected.status.exit_code()?
    assert actual.stdout == expected.stdout and actual.stderr == expected.stderr
  }
}
