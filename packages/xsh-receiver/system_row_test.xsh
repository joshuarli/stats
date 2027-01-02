use system_record
use system_row

type Row = {host_id: Str, reported_at_ms: Int, payload: Str}

proc rows(db: SqliteDb) -> Result[List[Row], Error] {
  sqlite.rows(db, "SELECT host_id, reported_at_ms, payload FROM host_system ORDER BY host_id")?.require()?
}

test node_parity_replacement_and_rollback [fs, error] {
  let expected = json.decode(p"packages/xsh-receiver/fixtures/node/system_row_test/cases.json".read_text()?)?.require(List[Str])?
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let dir = scratch.host_path()?
    let database = dir / "stats.sqlite"
    p"packages/xsh-receiver/fixtures/node-seed.sqlite".copy(to: database)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let a = system_record.System(agent: "a\"\\é", hostname: "主机", kernel: "k", arch: "x", threads: 1, os: null, model: null, cores: null, sockets: null, max_mhz: null)
      let b = system_record.System(agent: "b", hostname: "host", kernel: "k", arch: "x", threads: 4096, os: "Linux", model: "m\"\\😀", cores: 4096, sockets: 256, max_mhz: 100000)
      db.begin(mode: .Immediate)
      system_row.write(db, "host", 1, a)
      assert rows(db)? == [Row(host_id: "host", reported_at_ms: 1, payload: expected[0])]
      db.commit()
      db.begin(mode: .Immediate)
      system_row.write(db, "host", 2, b)
      assert rows(db)? == [Row(host_id: "host", reported_at_ms: 2, payload: expected[1])]
      db.rollback()
      assert rows(db)? == [Row(host_id: "host", reported_at_ms: 1, payload: expected[0])]
      db.begin(mode: .Immediate)
      system_row.write(db, "host", 3, b)
      db.commit()
      assert rows(db)? == [Row(host_id: "host", reported_at_ms: 3, payload: expected[1])]
      for mask in range(32) {
        let os = if mask % 2 == 1 { "o" } else { null }
        let model = if mask / 2 % 2 == 1 { "m" } else { null }
        let cores = if mask / 4 % 2 == 1 { 2 } else { null }
        let sockets = if mask / 8 % 2 == 1 { 3 } else { null }
        let max_mhz = if mask / 16 % 2 == 1 { 4 } else { null }
        let value = system_record.System(agent: "a", hostname: "h", kernel: "k", arch: "x", threads: 1, os:, model:, cores:, sockets:, max_mhz:)
        system_row.write(db, "other", mask, value)
        let stored = rows(db)?
        assert stored[1] == Row(host_id: "other", reported_at_ms: mask, payload: expected[mask + 2])
      }
      db.begin(mode: .Immediate)
      let invalid = [
        system_record.System(agent: "", hostname: "host", kernel: "k", arch: "x", threads: 1, os: null, model: null, cores: null, sockets: null, max_mhz: null),
        system_record.System(agent: "a", hostname: "h", kernel: "k", arch: "x", threads: 0, os: null, model: null, cores: null, sockets: null, max_mhz: null),
        system_record.System(agent: "a", hostname: "h", kernel: "k", arch: "x", threads: 1, os: "\n", model: null, cores: null, sockets: null, max_mhz: null),
        system_record.System(agent: "a", hostname: "h", kernel: "k", arch: "x", threads: 1, os: null, model: null, cores: 4097, sockets: null, max_mhz: null),
        system_record.System(agent: "a", hostname: "h", kernel: "k", arch: "x", threads: 1, os: null, model: null, cores: null, sockets: 257, max_mhz: null),
        system_record.System(agent: "a", hostname: "h", kernel: "k", arch: "x", threads: 1, os: null, model: null, cores: null, sockets: null, max_mhz: 100001),
      ]
      for value in invalid { assert system_row.write(db, "host", 4, value) is Err(_) }
      assert rows(db)?[0] == Row(host_id: "host", reported_at_ms: 3, payload: expected[1])
      db.rollback()
    }
    with check = sqlite.open(database, mode: .ReadOnly)? {
      let stored = sqlite.rows(check, "SELECT host_id, reported_at_ms, payload FROM host_system WHERE host_id = ?", ["host"])?.require(List[Row])?
      assert stored == [Row(host_id: "host", reported_at_ms: 3, payload: expected[1])]
    }
  }
}
