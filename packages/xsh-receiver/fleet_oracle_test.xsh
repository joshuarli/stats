use fixture
use history_decode
use history_window

pure table_has_values(table: history_decode.Table) -> Bool {
  for {key: name, value: values} in table.columns {
    for item in values {
      if item != null { return true }
    }
  }
  false
}

pure history_has_values(history: history_decode.History) -> Bool {
  if table_has_values(history.table) { return true }
  for series in history.series {
    if table_has_values(series.table) { return true }
  }
  false
}

test production_fleet_history_decodes_raw_and_rolled_families [fs, error] {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = scratch.host_path()? / "fleet.sqlite"
    p"packages/xsh-receiver/fixtures/node/linux-ingested.sqlite".copy(to: database)?
    let payload = p"packages/xsh-receiver/fixtures/node/fleet_oracle_test/rollup_payload.txt".read_text()?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO rollups (host_id,resolution,bucket_ms,coverage_ms,partial,payload) VALUES (?, '1m', ?, 0, 1, ?)", [fixture.HOST, 1793510340000, payload])?
    }
    let ranges: List[history_window.Range] = [.Hour, .Day]
    for range in ranges {
      let name = if range == .Hour { "hour" } else { "day" }
      let expected = fp"packages/xsh-receiver/fixtures/node/fleet_oracle_test/{name}.bin".read_bytes()?
      let candidate = fixture.read_history(database, fixture.HOST, fixture.NOW, range:, with_devices: true)?
      assert candidate == expected
      let decoded = history_decode.decode_bundle(candidate)?
      let resolution = if range == .Hour { "raw" } else { "1m" }
      let summary = decoded.histories.get("summary")?
      assert summary.resolution == resolution and summary.table.rows > 0
      assert table_has_values(summary.table)
      for kind in ["disks", "nets", "filesystems"] {
        let history = decoded.histories.get(kind)?
        assert history_has_values(history)
      }
    }
    let summary_frame = p"packages/xsh-receiver/fixtures/node/fleet_oracle_test/summary.bin".read_bytes()?
    assert history_decode.decode_bundle(summary_frame) is Err(_)
  }
}
