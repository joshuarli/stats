use native_analysis

type Fields = Map[Any]

proc capture(per_hour: Int = 1) -> Result[List[Fields], Error] {
  let length = per_hour * 24 + 1
  let start: Fields = {kind: "start", image: "stats:0123456789ab", version: 24, samplerPid: 3384,
    scriptSha256: "0".repeat(64)?, samples: length, intervalSeconds: 60, gaps: []}
  var rows = [start]
  for i in range(length) {
    let row: Fields = {kind: "sample", index: i, atMs: i * 3600000 / per_hour, latenessSeconds: 0.02,
      resources: {startedAt: "fixed", rssBytes: 1000, oomKilled: false},
      actors: {observation: {states: {unknown: 1}, truncated: false}},
      application: {cleanupBacklog: 0, liveInvocations: i, writes: {accepted: i}, databaseBytes: 100 + i},
      bridge: {producer: {queued: 0, sent: i, dropped: 0}}}
    rows = rows.push(row)
  }
  Ok(rows.push({kind: "end", complete: true, completedSamples: length, degradedSamples: 0}))
}

proc causes(rows: List[Fields]) -> Result[List[Str], Error] {
  let result = native_analysis.analyze(rows)?
  assert result.get("state")? == "blocked"
  result.get("causes")?.require(List[Str])
}

test missing_identity_and_coverage_block_acceptance {
  let rows = capture()?
  for key in ["image", "version", "samplerPid", "scriptSha256", "gaps"] {
    var changed = rows
    changed[0] = rows[0].remove(key)
    assert !causes(changed)?.is_empty(), key
  }
  for key in ["startedAt", "oomKilled"] {
    var changed = rows
    changed[1] = rows[1].set("resources", rows[1].get("resources")?.require(Fields)?.remove(key))
    assert "missing application process identity" in causes(changed)?
  }
}

test flat_series_reports_post_warmup_deltas {
  let result = native_analysis.analyze(capture(60)?)?
  assert result.get("state")? == "pass"
  assert result.get("traffic")?.require(Fields)?.get("accepted")?.require(Fields)?.get("delta")? == 1080
  assert result.get("retainedDatabaseBytes")?.require(Fields)?.get("final")? == 1540
}

test unavailable_groups_and_missing_records_block_acceptance {
  let rows = capture()?
  assert "collection not complete" in causes(rows[0..26])?
  assert "sample count or sequence mismatch" in causes(rows[0..2] + rows[3..])?
  for key in ["actors", "application", "resources", "bridge"] {
    var changed = rows
    changed[2] = rows[2].set(key, {unavailable: "timeout"})
    assert "sample error or unavailable group" in causes(changed)?
  }
}

test restart_and_late_observations_block_acceptance {
  var rows = capture()?
  rows[9] = rows[9].set("resources", {startedAt: "restarted", oomKilled: false, rssBytes: 1000})
  assert "application restart or OOM" in causes(rows)?
  rows[9] = rows[9].set("latenessSeconds", 61)
  assert "sample delayed by more than one interval" in causes(rows)?
}

test rss_comparison_excludes_warmup {
  var rows = capture()?
  for i in range(6) { rows[i + 1] = rows[i + 1].set("resources", {startedAt: "fixed", oomKilled: false, rssBytes: 100000}) }
  assert native_analysis.analyze(rows)?.get("state")? == "pass"
  for i in range(13) { rows[i + 13] = rows[i + 13].set("resources", {startedAt: "fixed", oomKilled: false, rssBytes: 1060}) }
  assert native_analysis.analyze(rows)?.get("state")? == "fail"
}

test rising_medians_are_not_a_plateau {
  var rows = capture()?
  for i in range(25) {
    rows[i + 1] = rows[i + 1].set("actors", {observation: {states: {unknown: i}, truncated: false}})
      .set("bridge", {producer: {queued: i, sent: i, dropped: 0}})
  }
  let result = native_analysis.analyze(rows)?
  assert result.get("measuredPlateauPass")? == false
  assert "upward hourly median trend: actors:observation" in causes(rows)?
  assert "upward hourly median trend: bridgeQueued" in causes(rows)?
}

test coverage_and_counter_regression_are_explicit {
  var rows = capture()?
  rows[0] = rows[0].set("gaps", ["runtime inbox unavailable"])
  assert native_analysis.analyze(rows)?.get("measuredPlateauPass")? == true
  assert "unobserved queue or lifecycle coverage remains" in causes(rows)?
  rows[9] = rows[9].set("application", {cleanupBacklog: 0, liveInvocations: 8, writes: {accepted: 0}, databaseBytes: 108})
  assert "counter regression: accepted" in causes(rows)?
}
