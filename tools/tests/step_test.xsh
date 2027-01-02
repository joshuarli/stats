##! Parity checks for the labelled step runner.
##! Expected output was recorded once from scripts/step.sh at c7a90118 into tools/fixtures/step_expected.json.
use step

test recorded_step_scenarios_match_reference {
  let expected = json.read(p"tools/fixtures/step_expected.json")?.require(Map[Any])?
  let scenarios = expected.get("scenarios")?.require(Map[Any])?
  let log_dir = p".work/tmp/step-golden"
  let runner = p".work/tmp/step-runner.xsh"
  runner.write("use step\nexit step.execute(p\".\", args)?\n")?
  for name in ["ok", "show", "fail", "token"] {
    log_dir.remove()?
    let scenario = scenarios.get(name)?.require(Map[Any])?
    let argv = [item.require(Str)? for item in scenario.get("args")?.require(List[Any])?]
    let plan = process.command_argv("xsh", ["xsh", runner.display(), "--", @argv], env: {STEP_LOG_DIR: ".work/tmp/step-golden"})
    let result = process.capture(plan)?
    let stdout = rx"""\([0-9]+s""".replace(result.stdout.decode_lossy(), with: "(0s")
    let stderr = result.stderr.decode_lossy()
    let code = result.status.exit_code()?
    assert code == scenario.get("exitCode")?.require(Int)?, f"{name}: exit {code}\n{stderr}"
    assert stdout == scenario.get("stdout")?.require(Str)?, f"{name}: stdout {stdout}"
    assert stderr == scenario.get("stderr")?.require(Str)?, f"{name}: stderr {stderr}"
    let expected_log = scenario.get("log")?.require(Str?)?
    if let text = expected_log {
      let log_name = if name == "ok" { "my-step.log" } else if name == "fail" { "bad-label.log" } else if name == "token" { "tok.log" } else { "show.log" }
      assert (log_dir / log_name).read_text()? == text, f"{name}: log content"
    }
  }
  log_dir.remove()?
}

test slug_uses_only_ascii_alphanumerics {
  assert step.slug("bad/label") == "bad-label"
  assert step.slug("a b.c") == "a-b-c"
  assert step.slug("ok_9") == "ok-9"
}
