use history_window

type Case = {range: Str?, from: Str?, to: Str?, now: Int, expected: history_window.Window?}

test selection_matches_node_history_query_and_shape {
  let source = r"""
import {historyQuery} from './cloudflare/src/aggregate.ts';
import {InstallationCore} from './cloudflare/src/core/installation/installation.ts';
const cases=[];
const add=(range,from,to,now)=>cases.push({range,from,to,now});
const safe=Number.MAX_SAFE_INTEGER;
for (const now of [-safe,-safe+1,-2592015001,-15001,-15000,-1,0,1,14999,15000,15001,1793510460000,1793510461234,safe-1,safe]) {
 for (const range of [null,'1h','6h','24h','7d','30d','','12h','1H',' 1h']) add(range,null,null,now);
}
for (let offset=0;offset<=30000;offset+=257) for (const sign of [-1,1]) for (const range of ['1h','30d']) add(range,null,null,sign*(safe-offset));
const now=1793510461234, raw=172800000, minute=604800000, span=43200000, max=2592000000;
for (const [from,to] of [
 ['0','1'],['00','00001'],['1','1'],['2','1'],['','1'],['1',''],['-1','2'],['+1','2'],['1.0','2'],['1e3','2000'],[' 1','2'],['１','2'],['0x1','2'],['999999999999999','9999999999999999'],['999999999999998','999999999999999'],
 ['0',String(max)],['0',String(max+1)],[String(now),String(now+1)],[String(now+100),String(now+10000)],[String(now-span),String(now+1)],
 ...[-1,0,1].flatMap(offset=>[[String(now-raw+offset),String(now-raw+offset+span)],[String(now-minute+offset),String(now-minute+offset+span+1)],[String(now-span+offset),String(now+offset)]])
]) add(null,from,to,now);
for (const range of [null,'1h','bad','']) for (const [from,to] of [[null,'1'],['0',null],['0','1']]) add(range,from,to,now);
const results=cases.map(c=>{
 const params=new URLSearchParams();
 for (const key of ['range','from','to']) if(c[key]!==null) params.set(key,c[key]);
 const query=historyQuery(params);
 if (query===null) return {...c,expected:null};
 const shape=InstallationCore.prototype.historyShape.call(null,query,c.now);
 return {...c,expected:{range:shape.range.range??null,from_ms:shape.fromMs,to_ms:shape.toMs,resolution:shape.resolution}};
});
process.stdout.write(JSON.stringify(results));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Case])?
  assert cases.len() > 600
  for item in cases {
    let actual = history_window.select(item.range, item.from, item.to, item.now)
    if actual != item.expected { test.fail(f"range={item.range ?? "null"} from={item.from ?? "null"} to={item.to ?? "null"} now={item.now}: got {json.encode(actual)?}, Node {json.encode(item.expected)?}") }
  }
}

test unsafe_clock_is_rejected {
  assert history_window.select(null, null, null, 9007199254740991 + 1) == null
  assert history_window.select("1h", null, null, -9007199254740991 - 1) == null
}
