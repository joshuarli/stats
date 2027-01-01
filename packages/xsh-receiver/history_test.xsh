use history

proc setup(database: Path) -> Result[Unit, Error] {
  with db = sqlite.open(database)? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, collection TEXT)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT, at_ms INTEGER, mono_ms INTEGER, delta TEXT, payload TEXT)")?
    let _ = db.execute("INSERT INTO hosts VALUES (?, ?)", ["host", "{\"sampleIntervalMs\":1000}"])?
    let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3601000, 1, "{\"intervalMs\":0,\"disks\":{},\"nets\":{}}", "{}"])?
    let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["host", 3602000, 2, "{\"intervalMs\":2000,\"cpu\":{\"user\":\"1\",\"system\":\"1\",\"idle\":\"1\",\"total\":\"3\"},\"disks\":{},\"nets\":{}}", "{\"cpuCount\":8}"])?
    let _ = db.execute("INSERT INTO samples VALUES (?, ?, ?, ?, ?)", ["other", 3602000, 2, "{}", "{}"])?
  }
}

pure f64(data: Bytes, offset: Int) -> Result[Float, Error] {
  bytes.unpack_float(data, offset, "binary64", "little")
}

test test_summary_columns_and_coverage {
  tempdir dir {
    let database = dir / "test.sqlite"
    setup(database)
    let frame = history.summary(database, "host", 3615000)?
    assert frame[..4] == b"STC1"
    let metadata_length = bytes.unpack_le(frame, 4, offset: 8)?
    let data = (16 + metadata_length + 7) / 8 * 8
    assert f64(frame, data)? == 3601000.0
    assert f64(frame, data + 8)? == 3602000.0
    assert f64(frame, data + 16)? == 0.0
    assert f64(frame, data + 24)? == 1000.0
    assert bytes.unpack_le(frame, 1, offset: data + 40)? == 2
    assert f64(frame, data + 56)? == 8.0
    assert bytes.unpack_le(frame, 1, offset: data + 64)? == 2
    assert bytes.unpack_le(frame, 1, offset: data + 73)? == 1
    assert bytes.unpack_le(frame, 1, offset: data + 80)? == 2
    assert f64(frame, data + 96)? == 33.333
    assert history.summary(database, "missing", 3615000) is Err(_)
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE samples SET payload = ? WHERE host_id = ? AND mono_ms = ?", ["{\"load\":{}}", "host", 2])?
    }
    assert history.summary(database, "host", 3615000) is Err(_)
  }
}
