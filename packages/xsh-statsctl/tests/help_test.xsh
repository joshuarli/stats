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
