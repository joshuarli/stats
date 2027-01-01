use filesystem_history
use history_data
use history_frame

type ExpectedColumn = {name: Str, values: List[Str]}
type ExpectedSeries = {id: Str, columns: List[ExpectedColumn]}
type Expected = {step_ms: Int, series: List[ExpectedSeries]}
type Fixture = {raw: List[history_data.Row], rolled: List[Str], raw_expected: Expected, rolled_expected: Expected}

# The control exercises the actual production aggregation and frame column builders.
proc node_fixture(count: Int) -> Result[Fixture, Error] {
  let source = r"""
import { computeDelta } from './cloudflare/src/delta.ts';
import { rowPoints, pointsFromRows, rollupFromRaw, rollupPoints } from './cloudflare/src/aggregate.ts';
import { hostHistoryColumns } from './cloudflare/src/history-frame.ts';
const count = Number(process.argv[1]);
const samples = Array.from({length: count}, (_, i) => ({
  seq: String(i+1), atMs: String(1000+i*15000), monoMs: String(i*15000), uptimeMs: String(i*15000),
  ...(i % 7 === 3 ? {} : {filesystems: [
    {id:'/data', type:'ext4', total:i%3 ? '18446744073709551615' : '9007199254740993', available:String(i*13)},
    ...(i % 4 === 0 ? [{id:'/boot',type:'xfs',total:'1001',available:String(700-i%50)}] : [])
  ]})
}));
const rows = samples.map((sample,i) => ({sample,delta:computeDelta(samples[i-1],sample,i%11===0?0:15000)}));
const raw = rows.map(({sample,delta}) => ({at_ms:Number(sample.atMs),payload:JSON.stringify(sample),delta:JSON.stringify(delta)}));
const rolls = [];
for (let i=0; i<rows.length; i+=4) rolls.push(rollupFromRaw(rows.slice(i,i+4),60000+i*15000,60000,null));
if (rolls.length) rolls[0].filesystems['/zero'] = {total:{sum:5,count:0},available:{sum:1,count:3}};
function project(series, interval) {
  const stride = Math.max(1,Math.ceil(Math.max(0,...series.map(s=>s.points.length))/900));
  const sampled = series.map(s=>({...s,points:s.points.filter((_,i)=>i%stride===0)}));
  const columns = hostHistoryColumns({hostId:'synthetic',kind:'filesystems',fromMs:0,toMs:20000000,resolution:'raw',stepMs:interval*stride,series:sampled});
  return {step_ms:interval*stride,series:columns.series.map(s=>({id:s.metadata.id,columns:s.rows.columns.map(c=>({name:c.name,values:Array.from(c.values, String)}))}))};
}
process.stdout.write(JSON.stringify({raw,rolled:rolls.map(JSON.stringify),raw_expected:project(pointsFromRows(rows.map(rowPoints),'filesystems'),15000),rolled_expected:project(rollupPoints(rolls,'filesystems'),60000)}));
"""
  let size = f"{count}"
  let output = run.capture --text node --input-type=module -e $source $size
  fail "Node filesystem control failed" unless output.status.ok
  json.decode(output.stdout)?.require()
}

pure matches(actual: history_frame.Group, expected: Expected) -> Bool {
  return false unless actual.step_ms == expected.step_ms and actual.series.len() == expected.series.len()
  for i in range(actual.series.len()) {
    let left = actual.series[i]
    let right = expected.series[i]
    return false unless left.id == right.id and left.name == null and left.columns.len() == right.columns.len()
    for j in range(left.columns.len()) {
      let col = left.columns[j]
      let want = right.columns[j]
      return false unless col.name == want.name and !col.is_byte and col.values.len() == want.values.len()
      for k in range(col.values.len()) {
        return false unless col.values[k] == want.values[k] as Float
      }
    }
  }
  true
}

test raw_and_rolled_match_node_with_sparse_devices_and_wide_gauges {
  let fixture = node_fixture(32)?
  assert matches(filesystem_history.project(.Raw(fixture.raw), 15000)?, fixture.raw_expected)
  let rolled = filesystem_history.project(.Rolled(fixture.rolled), 60000)?
  assert matches(rolled, fixture.rolled_expected)
  let zero = rolled.series[2]
  assert zero.id == "/zero" and zero.columns[1].values.len() == 1 and zero.columns[1].values[0] == 5.0
  assert zero.columns[2].values.len() == 1 and zero.columns[2].values[0] == 0.333
  assert filesystem_history.project(.Raw([]), 15000)? == history_frame.Group(15000, [])
  assert filesystem_history.project(.Rolled([]), 60000)? == history_frame.Group(60000, [])
}

test longest_filesystem_controls_sampling {
  let fixture = node_fixture(1060)?
  assert fixture.raw_expected.step_ms == 30000
  assert matches(filesystem_history.project(.Raw(fixture.raw), 15000)?, fixture.raw_expected)
}

test reject_malformed_filesystem_payloads_and_metadata {
  let row = history_data.Row(at_ms: 1, delta: "{\"intervalMs\":0}", payload: "{\"seq\":\"1\",\"atMs\":\"1\",\"monoMs\":\"1\",\"filesystems\":null}")
  assert filesystem_history.project(.Raw([row]), 15000) is Err(_)
  assert filesystem_history.project(.Raw([{...row, payload: "{}"}]), 15000) is Err(_)
  assert filesystem_history.project(.Raw([{...row, delta: "{"}]), 15000) is Err(_)
  let wrong = "{\"seq\":\"1\",\"atMs\":\"1\",\"monoMs\":\"1\",\"filesystems\":[{\"id\":\"/\",\"type\":\"ext4\",\"total\":\"18446744073709551616\",\"available\":\"1\"}]}"
  assert filesystem_history.project(.Raw([{...row, payload: wrong}]), 15000) is Err(_)
  let valid = "{\"seq\":\"1\",\"atMs\":\"1\",\"monoMs\":\"1\",\"filesystems\":[{\"id\":\"/\",\"type\":\"ext4\",\"total\":\"1\",\"available\":\"0\"}]}"
  let valid_group = filesystem_history.project(.Raw([{...row, payload: valid}]), 15000)?
  assert valid_group.series.len() == 1
  assert filesystem_history.project(.Raw([{...row, at_ms: 2, payload: valid}]), 15000) is Err(_)
  assert filesystem_history.project(.Raw([{...row, payload: valid.replace("ext4", with: "unknown")}]), 15000) is Err(_)
  let invalid_rollup = "{\"v\":1,\"bucketMs\":1,\"samples\":1,\"coverageMs\":0,\"partial\":true,\"filesystems\":{\"/\":{\"total\":{\"sum\":1,\"count\":-1},\"available\":{\"sum\":1,\"count\":1}}}}"
  assert filesystem_history.project(.Rolled([invalid_rollup]), 60000) is Err(_)
  assert filesystem_history.project(.Rolled([invalid_rollup.replace("-1", with: "null")]), 60000) is Err(_)
  assert filesystem_history.project(.Rolled(["{\"v\":1}"]), 60000) is Err(_)
  assert filesystem_history.project(.Raw([]), 0) is Err(_)
}
