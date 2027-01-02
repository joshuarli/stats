##! Basic CLI contract checks for the replacement task runner.

test no_argument_lists_targets {
  let result = run.capture --text xsh tasks.xsh
  assert result.status.exit_code()? == 0, result.stderr
  for target in ["fixtures", "fixtures-write", "agent-test", "agent-build", "add-host", "deploy-host", "rollback-host", "observer-deploy", "recovery-deploy", "smoke-deployed", "check", "clean"] {
    assert target in result.stdout, target
  }
}

test unknown_target_and_missing_option_values_are_usage_errors {
  let unknown = run.capture --text xsh tasks.xsh -- nope
  assert unknown.status.exit_code()? == 2
  assert "unknown target: nope" in unknown.stderr
  let missing = run.capture --text xsh tasks.xsh -- deploy-host --key
  assert missing.status.exit_code()? == 2
  assert "missing value for --key" in missing.stderr
  let extra = run.capture --text xsh tasks.xsh -- fixtures extra
  assert extra.status.exit_code()? == 2
  assert "unexpected argument: extra" in extra.stderr
}

test add_host_requires_a_name {
  let result = run.capture --text xsh tasks.xsh -- add-host-check
  assert result.status.exit_code()? == 2
  assert result.stderr.starts_with("usage: xsh tasks.xsh -- add-host --name")
  let key = run.capture --text xsh tasks.xsh -- deploy-host
  assert key.status.exit_code()? == 2
  assert key.stderr.starts_with("usage: xsh tasks.xsh -- deploy-host --key")
}
