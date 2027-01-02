##! Parity checks for the fixture corpus validator.
##! Expected output was recorded once with Node 26.13.1 from scripts/check-fixtures.mjs at c7a90118 into tools/fixtures/check_fixtures_expected.json.
use fixtures

test recorded_fixture_scenarios_match_the_reference {
  let expected = json.read(p"tools/fixtures/check_fixtures_expected.json")?.require(Map[Any])?
  let scenarios = expected.get("scenarios")?.require(Map[Any])?
  let work = p".work/tmp/check-fixtures-test"
  work.remove()?
  for name in ["valid", "fail"] {
    let root = work / name
    let spec_path = p"tools/fixtures/check_fixtures" / f"{name}.json"
    let spec = json.read(spec_path)?.require(Map[Any])?
    let files = spec.get("files")?.require(Map[Any])?
    for {key, value} in files {
      let path = root / key
      path.parent().mkdir(parents: true)?
      path.write(value.require(Str)?)?
    }
    let scenario = scenarios.get(name)?.require(Map[Any])?
    let result = fixtures.check(root)?
    let expected_stderr = scenario.get("stderr")?.require(Str)?
    let actual_stderr = if result.failures.is_empty() { "" } else { result.failures.join("\n") + "\n" }
    assert actual_stderr == expected_stderr, f"{name}: stderr differs: {actual_stderr}"
    let expected_exit = scenario.get("exitCode")?.require(Int)?
    let actual_exit = if result.failures.is_empty() { 0 } else { 1 }
    assert actual_exit == expected_exit, f"{name}: exit differs"
    if expected_exit == 0 {
      let expected_stdout = scenario.get("stdout")?.require(Str)?
      let actual_stdout = f"fixtures: {result.summary.batches} batches, {result.summary.malformed} malformed frames, {result.summary.acknowledgments} acknowledgments, {result.summary.annotated} annotated vectors checked\n"
      assert actual_stdout == expected_stdout, f"{name}: stdout differs"
    }
  }
  work.remove()?
}

test repository_fixture_command_succeeds {
  let output = run.capture --text xsh scripts/check-fixtures.xsh
  assert output.status.exit_code()? == 0, output.stderr
  assert output.stderr == ""
  assert output.stdout.starts_with("fixtures: ")
  assert " annotated vectors checked" in output.stdout
}
