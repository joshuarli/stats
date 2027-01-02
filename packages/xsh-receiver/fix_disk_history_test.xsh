use disk_history
use history_data
use history_frame

pure disk_group(count: Int, rolled: Bool) -> Str {
  let entries = collect {
    for i in range(count) {
      let id = f"8:{i}"
      if rolled {
        yield f"\"{id}\":{{\"reads\":\"0\",\"readSectors\":\"0\",\"writes\":\"0\",\"writeSectors\":\"0\",\"coveredMs\":\"1000\"}}"
      } else {
        yield f"\"{id}\":{{\"id\":\"{id}\",\"name\":\"sd{i}\",\"reads\":\"1\",\"readSectors\":\"1\",\"writes\":\"1\",\"writeSectors\":\"1\"}}"
      }
    }
  }
  "{" + entries.join(",") + "}"
}

test rollup_disks_are_not_capped_at_sixteen {
  let payload = f"{{\"v\":1,\"bucketMs\":0,\"coverageMs\":1000,\"disks\":{disk_group(20, true)}}}"
  let group = disk_history.project(.Rolled([payload]), 15000)?
  assert group.series.len() == 20
}

test raw_samples_still_cap_at_sixteen_disks {
  let delta = f"{{\"intervalMs\":1,\"disks\":{disk_group(17, false)}}}"
  let row = history_data.Row(at_ms: 1, payload: r"""{"atMs":"1"}""", delta:)
  assert disk_history.project(.Raw([row]), 15000) is Err(_)
}
