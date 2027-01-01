use native_series

type Pair = {text: Str, payload: Map[Any]}

proc oracle(file: Path) -> Result[Pair, Error] {
  let source = r"""
import {readFileSync} from 'node:fs';
import {nativeSeriesCommand} from '../../cloudflare/src/cli/commands/native-series.ts';
const data=JSON.parse(readFileSync(process.argv[1], 'utf8'));
const context={option:name=>name==='family'?'rss_bytes':undefined,now:()=>3600000,http:{getJson:async(_path,decode)=>({kind:'ok',value:decode(data)})}};
const {result,text}=await nativeSeriesCommand.execute(context);
process.stdout.write(JSON.stringify({payload:result.payload,text:text.join('\n')+'\n'}));
"""
  let output = run.text node --input-type=module -e $source $file
  json.decode(output)?.require()
}

proc pair(body: Str) {
  with root = fs.tempdir_in(p"../../.work/tmp")? {
    let directory = root.host_path()?
    let body_path = directory / "body.json"
    body_path.write(body)
    (directory / "native_series.xsh").write(p"native_series.xsh".read_text()?)
    (directory / "display.xsh").write(p"display.xsh".read_text()?)
    let wrapper = r"""
use native_series
let body = (args[0] as Path).read_text()?
let machine = args[1] == "json"
let payload = native_series.render(body, machine)?
if machine { print (json.encode(payload)?) }
"""
    let script = directory / "test.xsh"
    script.write(wrapper)
    let expected = oracle(body_path)?
    let text = run.text xsh $script -- $body_path text
    if text != expected.text { test.fail(f"XSH: {text}\nNode: {expected.text}") }
    let output = run.text xsh $script -- $body_path json
    let actual = json.decode(output)?.require(Map[Any])?
    assert json.encode(actual)? == json.encode(expected.payload)?
  }
}

test actual_node_command_matches_native_series_rendering {
  pair(r"""{"family":"rss_bytes","fromMs":0,"toMs":3600000,"identities":[],"points":[]}""")
  pair(r"""{"family":"rss_bytes","fromMs":1700000000000,"toMs":1700003600000,"identities":[null,{"release":"release-a","sourceCommit":"abcdef0","node":"v26.13.1","processStartMs":1699999999999,"schemas":{"installation":1}}],"points":[{"atMs":1700000000000,"identity":0,"value":null},{"atMs":1700000001000,"identity":1,"value":0},{"atMs":1700000002000,"identity":1,"value":123456789.25},{"atMs":1700000003000,"identity":1,"value":{"installation":1,"observe:stats":2,"metrics:infra":3,"missing":null}}]}""")
  pair(r"""{"family":"event_loop_utilization","fromMs":0,"toMs":1,"identities":[{}],"points":[{"atMs":0,"identity":0,"value":0.000001},{"atMs":0,"identity":0,"value":0.0000001},{"atMs":0,"identity":0,"value":0.30000000000000004},{"atMs":0,"identity":0,"value":1e21},{"atMs":0,"identity":0,"value":1e-7},{"atMs":0,"identity":0,"value":-0.000001},{"atMs":0,"identity":0,"value":1.0}]}""")
  pair(r"""{"family":"start_time_ms","fromMs":253402300800000,"toMs":8640000000000000,"identities":[{}],"points":[{"atMs":253402300800000,"identity":0,"value":1}]}""")
}

test identity_preserves_missing_null_and_producer_schema_fields {
  pair(r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[{},null,{"release":null,"sourceCommit":null,"node":"v26.13.1","processStartMs":null,"schemas":{"installation":1,"applicationEvents":2,"metrics":"v1","metricsCatalog":3,"observations":null}},{"schemas":null}],"points":[{"atMs":0,"identity":0,"value":1},{"atMs":0,"identity":1,"value":2},{"atMs":0,"identity":2,"value":{"z":1,"a":null}},{"atMs":0,"identity":3,"value":null}]}""")
}

test unknown_identity_and_schema_fields_fail_closed {
  let base = r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[IDENTITY],"points":[{"atMs":0,"identity":0,"value":1}]}"""
  for identity in ["{\"unexpected\":1}", "{\"schemas\":{\"unexpected\":1}}", "{\"schemas\":{\"installation\":[]}}"] {
    assert native_series.render(base.replace("IDENTITY", with: identity), true) is Err(_)
  }
  assert native_series.render(base.replace("IDENTITY", with: "{}").replace("rss_bytes", with: "unknown"), true) is Err(_)
}

test newest_fifty_and_dense_identity_indexes_match_node {
  var rows = []
  for i in range(52) {
    let index = i % 2
    rows += [f"""{{"atMs":{i},"identity":{index},"value":{i}}}"""]
  }
  let body = f"""{{"family":"gc_count","fromMs":0,"toMs":60000,"identities":[{{"release":"a"}},{{"release":"b"}}],"points":[{rows.join(",")}]}}"""
  pair(body)
}

test finite_number_rendering_matches_node {
  let source = r"""
let state=123456789;
const cases=[];
for(let batch=0;batch<4;batch++) {
  const points=[];
  for(let i=0;i<50;i++) {
    state=(Math.imul(state,1664525)+1013904223)>>>0;
    const value=(state/4294967296)*10**((i%19)-10);
    points.push({atMs:i,identity:0,value});
  }
  cases.push(JSON.stringify({family:'event_loop_utilization',fromMs:0,toMs:1000,identities:[{}],points}));
}

process.stdout.write(JSON.stringify(cases));
"""
  let output = run.text node --input-type=module -e $source
  let cases = json.decode(output)?.require(List[Str])?
  for body in cases { pair(body) }
}

test full_day_database_series_preserves_order_and_size {
  let source = r"""
const names=['installation','observe:stats','metrics:infra',...Array.from({length:14},(_,i)=>`observe:service-${i}`)];
const points=Array.from({length:8640},(_,i)=>({atMs:1700000000000+i*10000,identity:i<4320?0:1,value:Object.fromEntries(names.map((name,j)=>[name,123456789+i+j]))}));
const identities=[{release:'release-a',sourceCommit:'abcdef0',node:'v26.13.1',processStartMs:1699999990000},{release:'release-b',sourceCommit:'abcdef1',node:'v26.13.1',processStartMs:1700043190000}];
process.stdout.write(JSON.stringify({family:'sqlite_main_bytes',fromMs:1700000000000,toMs:1700086400000,identities,points}));
"""
  let body = run.text node --input-type=module -e $source
  assert body.byte_len() > 1048576 and body.byte_len() < 8388608
  pair(body)
}

test invalid_shapes_match_node_decoder_errors {
  let cases = ["null", "[]", "{}", r"""{"family":"rss_bytes","fromMs":0.5,"toMs":1,"identities":[],"points":[]}""", r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[],"points":[{"atMs":0,"identity":0,"value":1}]}""", r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[{}],"points":[{"atMs":0,"identity":0}]}"""]
  let source = r"""
import {nativeSeriesCommand} from '../../cloudflare/src/cli/commands/native-series.ts';
const context={option:name=>name==='family'?'rss_bytes':undefined,now:()=>3600000,http:{getJson:async(_path,decode)=>({kind:'ok',value:decode(JSON.parse(process.argv[1]))})}};
try {await nativeSeriesCommand.execute(context);process.stdout.write('accepted')} catch(error) {process.stdout.write(error.message)}
"""
  for body in cases {
    let expected = run.text node --input-type=module -e $source $body
    let actual = native_series.render(body, true)
    if let Err(error) = actual { assert error.message == expected } else { test.fail("accepted invalid series") }
  }
}

test malformed_series_and_unsupported_values_fail_closed {
  let invalid = [
    "null", "[]", "{}",
    r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[],"points":[{"atMs":0,"identity":0,"value":1}]}""",
    r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[{}],"points":[{"atMs":0,"identity":0}]}""",
    r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[{}],"points":[{"atMs":0,"identity":-1,"value":1}]}""",
    r"""{"family":"rss_bytes","fromMs":0.5,"toMs":1,"identities":[],"points":[]}""",
    r"""{"family":"rss_bytes","fromMs":9007199254740992,"toMs":1,"identities":[],"points":[]}""",
    r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[{}],"points":[{"atMs":0,"identity":0,"value":[1]}]}""",
    r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[{}],"points":[{"atMs":0,"identity":0,"value":9007199254740993}]}""",
    r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[{}],"points":[{"atMs":0,"identity":0,"value":100000000000000000000}]}"""
  ]
  for body in invalid { assert native_series.render(body, true) is Err(_) }
  let row = r"""{"atMs":0,"identity":0,"value":1}"""
  let overflow = "[" + [row for _ in range(8641)].join(",") + "]"
  let body = f"""{{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[{{}}],"points":{overflow}}}"""
  assert native_series.render(body, true) is Err(_)
}
