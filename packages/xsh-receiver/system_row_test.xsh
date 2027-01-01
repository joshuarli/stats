use system_record
use system_row

type Row = {host_id: Str, reported_at_ms: Int, payload: Str}

proc rows(db: SqliteDb) -> Result[List[Row], Error] {
  sqlite.rows(db, "SELECT host_id, reported_at_ms, payload FROM host_system ORDER BY host_id")?.require()?
}

test node_parity_replacement_and_rollback {
  let node = r"""
import { normalizeSystem } from './cloudflare/src/ingest/sample.ts';
import { canonicalJson } from './cloudflare/src/protocol.ts';
const systems = [
 {agent:'a"\\é',hostname:'主机',kernel:'k',arch:'x',threads:1},
 {agent:'b',hostname:'host',kernel:'k',arch:'x',threads:4096,os:'Linux',model:'m"\\😀',cores:4096,sockets:256,maxMhz:100000},
];
for (let mask = 0; mask < 32; mask++) systems.push({agent:'a',hostname:'h',kernel:'k',arch:'x',threads:1,
 ...(mask & 1 ? {os:'o'} : {}), ...(mask & 2 ? {model:'m'} : {}),
 ...(mask & 4 ? {cores:2} : {}), ...(mask & 8 ? {sockets:3} : {}), ...(mask & 16 ? {maxMhz:4} : {})});
process.stdout.write(JSON.stringify(systems.map(s => canonicalJson(normalizeSystem(s)))));
"""
  let output = run.text node --input-type=module -e $node
  let expected = json.decode(output)?.require(List[Str])?
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let dir = scratch.host_path()?
    let database = dir / "stats.sqlite"
    let token_file = dir / "token"
    token_file.write("nft_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", mode: 0o600)
    run node packages/xsh-receiver/oracle/oracle.ts setup $database $token_file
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
    let read = r"""
import { DatabaseSync } from 'node:sqlite';
const db = new DatabaseSync(process.argv[1], {readOnly:true});
const row = db.prepare('SELECT host_id, reported_at_ms, payload FROM host_system WHERE host_id = ?').get('host');
process.stdout.write(JSON.stringify(row));
db.close();
"""
    let result = run.text node --input-type=module -e $read $database
    assert json.decode(result)?.require(Row)? == Row(host_id: "host", reported_at_ms: 3, payload: expected[1])
  }
}
