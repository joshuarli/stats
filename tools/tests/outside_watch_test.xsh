##! Parity checks for outside-watch endpoint probing and issue handling.
##! Expected results were recorded once with Node 26.13.1 from .github/workflows/scripts/outside-watch.ts at c7a90118 into tools/fixtures/outside_watch_expected.json.

test recorded_outside_watch_scenarios_match_reference {
  let fixture_path = p"tools/fixtures/outside_watch_expected.json"
  let result = run.capture --text xsh .github/workflows/scripts/outside-watch-harness.xsh -- $fixture_path
  assert result.status.exit_code()? == 0, result.stderr
  let observed = json.decode(result.stdout)?.require(List[Any])?
  let fixture = json.read(fixture_path)?.require(Map[Any])?
  let scenarios = fixture.get("scenarios")?.require(List[Any])?
  let expected = [scenario.require(Map[Any])?.get("expected") ?? null for scenario in scenarios]
  assert observed.len() == expected.len()
  for index in range(expected.len()) {
    let wanted = expected[index]
    assert json.encode(observed[index])? == json.encode(wanted)?, f"scenario {index}: {json.encode(observed[index])?}"
  }
}
