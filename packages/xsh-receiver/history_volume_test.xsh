use history_data
use history_volume
use history_window

type PayloadRow = {payload: Str}
const NOW = 1800000000000

proc setup(database: Path) {
  let source = r"""
import {DatabaseSync} from 'node:sqlite';
import {computeDelta} from './cloudflare/src/delta.ts';
import {rollupFromRaw,combineRollups} from './cloudflare/src/aggregate.ts';
const path=process.argv[1], db=new DatabaseSync(path), now=1800000000000, day=86400000;
db.exec('CREATE TABLE samples(host_id TEXT, at_ms INTEGER, received_at_ms INTEGER, delta TEXT, payload TEXT); CREATE TABLE rollups(host_id TEXT,resolution TEXT,bucket_ms INTEGER,payload TEXT)');
const offsets=[8*day+1000,7*day+1,7*day,7*day-1,2*day+1,2*day,2*day-1,7200001,3600001,3600000,60001,60000,1,0,0];
const base=9223372036854775808n;
const net=(id,n)=>({id,rxBytes:String(n),rxPackets:String(n),rxDrops:'0',rxErrors:'0',txBytes:String(n+2n),txPackets:String(n),txErrors:'0'});
const disk=(id,n)=>({id,name:'synthetic',reads:String(n),readSectors:String(n+3n),writes:String(n),writeSectors:String(n+4n)});
const rows=[];
for(let i=0;i<offsets.length;i++){
 const at=now-offsets[i], n=base+BigInt(i)*100n;
 const sample={seq:String(i+1),atMs:String(at),monoMs:String(i*1000+1),uptimeMs:String(i===offsets.length-1?18446744073709551615n:18446744073709551615n-BigInt(i)),disks:[disk('8:0',n),disk('8:1',BigInt(i))],nets:[net('eth0',n),net('eth1',BigInt(i))]};
 const prev=rows.at(-1)?.sample, elapsed=prev===undefined?0:at-Number(prev.atMs), delta=computeDelta(prev,sample,elapsed);
 rows.push({sample,delta,at,received:now+i});
}
db.exec('BEGIN');
const insert=db.prepare('INSERT INTO samples VALUES (?,?,?,?,?)');
for(const row of rows)insert.run('host',row.at,row.received,JSON.stringify(row.delta),JSON.stringify(row.sample));
insert.run('other',now,now,JSON.stringify({intervalMs:1,disks:{},nets:{}}),JSON.stringify({atMs:String(now),uptimeMs:'123'}));
const minute=new Map();
for(const row of rows){const key=Math.floor(row.at/60000)*60000;const values=minute.get(key)??[];values.push(row);minute.set(key,values)}
const roll=db.prepare('INSERT INTO rollups VALUES (?,?,?,?)'), hours=new Map();
for(const [at,values] of minute){const payload=rollupFromRaw(values,at,60000,null); roll.run('host','1m',at,JSON.stringify(payload));const hour=Math.floor(at/3600000)*3600000;const list=hours.get(hour)??[];list.push(payload);hours.set(hour,list)}
for(const [at,values] of hours)roll.run('host','1h',at,JSON.stringify(combineRollups(values,at,3600000,null)));
db.exec('COMMIT');db.close();
"""
  run node --input-type=module -e $source $database
}

proc oracle(database: Path, host: Str, from_ms: Int, to_ms: Int, kind: Str, now: Int) -> Result[Str, Error] {
  let source = r"""
import {DatabaseSync} from 'node:sqlite';
import {nodeSqlScopes} from './cloudflare/src/node/sql.ts';
import {rowPoints} from './cloudflare/src/aggregate.ts';
import {parseDelta} from './cloudflare/src/delta.ts';
import {rawWindowVolume,rolledWindowVolume} from './cloudflare/src/core/installation/window-volume.ts';
import {sinceBootVolume} from './cloudflare/src/host-volume.ts';
const [path,host,first,last,kind,clock]=process.argv.slice(1), from=Number(first),to=Number(last),now=Number(clock);
const db=new DatabaseSync(path,{readOnly:true});
try {
 const sql=nodeSqlScopes(db).open();
 let data;
 if(kind==='raw') {
  const rows=db.prepare('SELECT delta,payload FROM samples WHERE host_id=? AND at_ms>=? AND at_ms<=? ORDER BY at_ms,received_at_ms').all(host,from,to).map(r=>rowPoints({sample:JSON.parse(r.payload),delta:parseDelta(r.delta)}));
  data=rawWindowVolume(rows);
 } else {
  const payloads=db.prepare('SELECT payload FROM rollups WHERE host_id=? AND resolution=? AND bucket_ms>=? AND bucket_ms<=? ORDER BY bucket_ms').all(host,kind,from,to).map(r=>JSON.parse(r.payload));
  data=rolledWindowVolume(sql,host,{fromMs:from,toMs:to},kind,now,payloads);
 }
 const latest=db.prepare('SELECT payload FROM samples WHERE host_id=? ORDER BY at_ms DESC,received_at_ms DESC LIMIT 1').get(host);
 process.stdout.write(JSON.stringify({...data,...sinceBootVolume(latest===undefined?undefined:JSON.parse(latest.payload))}));
} finally {db.close()}
"""
  let first = f"{from_ms}"
  let last = f"{to_ms}"
  let clock = f"{now}"
  let output = run.text node --input-type=module -e $source $database $host $first $last $kind $clock
  Ok(output)
}

proc compare(database: Path, host: Str, from_ms: Int, to_ms: Int, resolution: history_window.Resolution, now = NOW) {
  let kind = match resolution { history_window.Raw => "raw", history_window.Minute => "1m", history_window.Hourly => "1h" }
  let expected = oracle(database, host, from_ms, to_ms, kind, now)?
  with db = sqlite.open(database, mode: .ReadOnly)? {
    db.begin()
    let source: history_data.Source = if resolution == .Raw {
      let rows = sqlite.rows(db, "SELECT at_ms,delta,payload FROM samples WHERE host_id=? AND at_ms>=? AND at_ms<=? ORDER BY at_ms,received_at_ms", [host, from_ms, to_ms])?.require(List[history_data.Row])?
      let source: history_data.Source = .Raw(rows)
      source
    } else {
      let rows = sqlite.rows(db, "SELECT payload FROM rollups WHERE host_id=? AND resolution=? AND bucket_ms>=? AND bucket_ms<=? ORDER BY bucket_ms", [host, kind, from_ms, to_ms])?.require(List[PayloadRow])?
      let source: history_data.Source = .Rolled([row.payload for row in rows])
      source
    }
    let result = history_volume.load(db, host, source, from_ms, to_ms, resolution, now)?
    assert db.in_transaction()?
    let actual = history_volume.serialize(result)?
    if actual != expected { test.fail(f"{kind} {from_ms}..{to_ms}: XSH {actual}; Node {expected}") }
    db.rollback()
  }
}

test raw_and_rolled_window_edges_match_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "volume.sqlite"
    setup(database)
    let day = 86400000
    for bounds in [[NOW - 60000, NOW], [NOW - 1, NOW - 1], [NOW - day, NOW - day + 1]] { compare(database, "host", bounds[0], bounds[1], .Raw) }
    for bounds in [[NOW - 3600001, NOW - 1], [NOW - 60001, NOW], [NOW - 2 * day - 1, NOW - 2 * day + 60001], [NOW - 2 * day, NOW - 2 * day + 1], [NOW - 2 * day + 1, NOW - 2 * day + 1]] { compare(database, "host", bounds[0], bounds[1], .Minute) }
    for bounds in [[NOW - 3600001, NOW], [NOW - 7200000, NOW - 3600001], [NOW - 7 * day - 1, NOW - 7 * day + 3600001], [NOW - 7 * day, NOW - 7 * day + 1], [NOW - 8 * day, NOW - 7 * day - 1], [NOW - 30 * day, NOW], [NOW - 1, NOW]] { compare(database, "host", bounds[0], bounds[1], .Hourly) }
    assert "\"boundaryLimited\":true" in oracle(database, "host", NOW - 2 * day - 1, NOW - 2 * day + 60001, "1m", NOW)?
    assert "\"boundaryLimited\":true" in oracle(database, "host", NOW - 7 * day - 1, NOW - 7 * day + 3600001, "1h", NOW)?
    assert "\"uptimeMs\":\"18446744073709551615\"" in oracle(database, "host", NOW - 1, NOW, "raw", NOW)?
    let kinds: List[history_window.Resolution] = [.Raw, .Minute, .Hourly]
    for kind in kinds { compare(database, "missing", NOW - 3600000, NOW, kind) }
  }
}

test raw_and_edge_zero_interval_follow_distinct_node_rules {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "volume.sqlite"
    setup(database)
    let delta = r"""{"intervalMs":0,"disks":{"8:0":{"readSectors":"7","writeSectors":"0"}},"nets":{"eth0":{"rxBytes":"11"}}}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE samples SET delta=? WHERE host_id=? AND at_ms=?", [delta, "host", NOW - 1])?
    }
    compare(database, "host", NOW - 1, NOW - 1, .Raw)
    compare(database, "host", NOW - 1, NOW - 1, .Minute)
    compare(database, "host", NOW - 1, NOW - 1, .Hourly)
    assert "\"window\":{}" in oracle(database, "host", NOW - 1, NOW - 1, "raw", NOW)?
    assert "\"diskReadBytes\":\"3584\"" in oracle(database, "host", NOW - 1, NOW - 1, "1m", NOW)?
  }
}

test named_ranges_crossing_epoch_match_node_edges {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "volume.sqlite"
    setup(database)
    let delta = r"""{"intervalMs":1000,"disks":{},"nets":{"eth0":{"id":"eth0","rxBytes":"7","rxPackets":"0","rxDrops":"0","rxErrors":"0","txBytes":"3","txPackets":"0","txErrors":"0"}}}"""
    let sample = r"""{"atMs":"0"}"""
    let rollup = r"""{"bucketMs":0,"disks":{},"nets":{"eth0":{"rxBytes":"7","txBytes":"3"}}}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO samples VALUES (?,?,?,?,?)", ["host", 0, 0, delta, sample])?
      let _ = db.execute("INSERT INTO rollups VALUES (?,?,?,?)", ["host", "1m", 0, rollup])?
      let _ = db.execute("INSERT INTO rollups VALUES (?,?,?,?)", ["host", "1h", 0, rollup])?
    }
    compare(database, "host", -3600000, 0, .Raw, now: 1000)
    compare(database, "host", -60001, 0, .Minute, now: 1000)
    compare(database, "host", -3600001, 0, .Hourly, now: 1000)
    compare(database, "host", -2592000000, 0, .Hourly, now: 1000)
  }
}

test malformed_and_mismatched_sources_fail_closed {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = root.host_path()? / "volume.sqlite"
    setup(database)
    with db = sqlite.open(database, mode: .ReadOnly)? {
      assert history_volume.load(db, "host", .Raw([]), 0, NOW, .Minute, NOW) is Err(_)
      assert history_volume.load(db, "host", .Rolled([]), 0, NOW, .Raw, NOW) is Err(_)
      assert history_volume.load(db, "host", .Raw([]), -9007199254740992, NOW, .Raw, NOW) is Err(_)
      let invalid = history_data.Row(at_ms: NOW, delta: r"""{"intervalMs":1,"disks":{"8:0":{"readSectors":"-1"}},"nets":{}}""", payload: "{}")
      assert history_volume.load(db, "host", .Raw([invalid]), 0, NOW, .Raw, NOW) is Err(_)
      let broken = r"""{"bucketMs":1799999940000,"disks":{"8:0":{"readSectors":null}},"nets":{}}"""
      assert history_volume.load(db, "host", .Rolled([broken]), NOW - 60000, NOW, .Minute, NOW) is Err(_)
    }
  }
}
