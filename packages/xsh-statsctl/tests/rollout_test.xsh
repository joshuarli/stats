use display
use rollout

pure fixture() -> Str {
  r"""{"rolloutId":"00000000-0000-4000-8000-000000000001","atMs":1700000000000,"previousRolloutId":null,"introduced":["new"],"state":"measured","baselineMs":3600000,"newIssues":[],"regressions":[],"versions":[{"version":"old","label":"v1","introduced":false,"requests":1000,"failed":10},{"version":"new","label":"v2","introduced":true,"requests":1000,"failed":100}],"routes":[{"stage":"worker","label":"GET /cart","versions":[{"version":"old","requests":1000,"cpuMeanMs":2,"cpuStdErrMs":0.1,"p50CpuMs":2,"p95CpuMs":2,"p50WallMs":1,"p95WallMs":2},{"version":"new","requests":1000,"cpuMeanMs":5,"cpuStdErrMs":0.1,"p50CpuMs":5,"p95CpuMs":5,"p50WallMs":1,"p95WallMs":2}]}]}"""
}
pure id() -> Str { "00000000-0000-4000-8000-000000000001" }
pure issue() -> Str { r"""{"fingerprint":"f","name":"TypeError","operation":"request.checkout","frame":"pay (src/pay.ts:9)","occurrences":4,"firstAtMs":1}""" }

proc node(body: Str) -> Result[Map[Any], Error] {
  let script = r"""
import {observeRolloutsCommand} from '../../cloudflare/src/cli/commands/observe-rollouts.ts';
const body = JSON.parse(process.argv[1]);
const id = '00000000-0000-4000-8000-000000000001';
const project = {id:'stats',name:'STATS',worker:'stats',workerBilling:'requests-and-cpu',buckets:[],durableObjectNamespaces:[],d1Databases:[],probes:[],collector:{lastRunAtMs:null,lastSuccessAtMs:null,lastError:null,stale:false}};
const history = {projectId:'stats',worker:'stats',enabled:true,sync:null,versions:[],deployments:[{id,atMs:1700000000000,source:'api',message:null,deferred:false,versions:[{id:'00000000-0000-4000-8000-000000000002',percentage:100}]}]};
const context = {option:()=>undefined,now:()=>1700018000000,http:{getJson:async (path,decode)=>({kind:'ok',value:decode(path==='/api/v1/projects'?[project]:path.endsWith('/deployments')?history:body)})}};
try {const {result,text}=await observeRolloutsCommand.execute(context); console.log(JSON.stringify({ok:true,payload:result.payload,windows:result.windows,identities:result.identities,text,exit:result.exit}));} catch {console.log(JSON.stringify({ok:false}));}
"""
  let output = run.text env -i /opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node --experimental-strip-types --input-type=module -e $script $body
  Ok(json.decode(output)?.require()?)
}

proc pair(body: Str) {
  let expected = node(body)?
  assert expected.get("ok")?.require(Bool)?
  let impact = rollout.finding(json.decode(body)?, "stats", id())?
  let findings: List[rollout.Finding] = collect { if let value = impact.finding { yield value } }
  let result = rollout.render(rollout.window("3h", "24h", 1700018000000)?, [rollout.Checked("stats", 1)], findings, [id()])?
  let actual: Map[Any] = {ok: true, payload: result.payload, windows: result.windows, identities: result.identities, text: result.text, exit: result.exit}
  let got = json.encode(actual)?
  let want = json.encode(expected)?
  let compare = "const assert=require('node:assert/strict'); assert.deepStrictEqual(JSON.parse(process.argv[1]),JSON.parse(process.argv[2]));"
  run env -i /opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node -e $compare $got $want
}

test oracle_findings_and_text {
  pair(fixture())
  pair(fixture().replace("\"newIssues\":[]", with: "\"newIssues\":[" + issue() + "]").replace("\"regressions\":[]", with: "\"regressions\":[" + issue() + "]"))
  pair(fixture().replace("\"failed\":100", with: "\"failed\":10").replace("\"cpuMeanMs\":5", with: "\"cpuMeanMs\":2"))
  pair(fixture().replace("\"state\":\"measured\"", with: "\"state\":\"expired\""))
  pair(fixture().replace("\"cpuStdErrMs\":0.1", with: "\"cpuStdErrMs\":null"))
  pair(fixture().replace("\"failed\":100", with: "\"failed\":0").replace("\"cpuMeanMs\":5", with: "\"cpuMeanMs\":1").replace("\"label\":\"v2\"", with: "\"label\":null"))
  let many = [issue() for _ in range(50)].join(",")
  pair(fixture().replace("\"newIssues\":[]", with: "\"newIssues\":[" + many + "]").replace("\"regressions\":[]", with: "\"regressions\":[" + many + "]"))
  let extra = r""",{"version":"old2","requests":2000,"cpuMeanMs":4,"cpuStdErrMs":0.2,"p50CpuMs":4,"p95CpuMs":4,"p50WallMs":1,"p95WallMs":2}"""
  pair(fixture().replace("\"p95WallMs\":2}]}", with: "\"p95WallMs\":2}" + extra + "]}"))
}

test options_bounds {
  display.table([["a", "b"]])
  let window = rollout.window("3h", "24h", 1700018000000)?
  assert window.startedFromMs == 1699931600000 and window.startedToMs == 1700007200000
  assert rollout.window("1m", "9999d", 1700018000000) is Ok(_)
  for bad in ["0m", "01m", "10000m", "1s", "1M", "1.5h", "", "-1h"] { assert rollout.window(bad, "24h", 1700018000000) is Err(_) }
  assert rollout.window("24h", "24h", 1700018000000) is Err(_)
  assert rollout.window("2d", "1d", 1700018000000) is Err(_)
  assert rollout.window("1m", "2m", -1) is Err(_)
}

test strict_noise_threshold_and_missing_data {
  let exact = fixture().replace("\"failed\":100", with: "\"failed\":10").replace("\"cpuStdErrMs\":0.1", with: "\"cpuStdErrMs\":0").replace("\"cpuMeanMs\":5", with: "\"cpuMeanMs\":2")
  assert rollout.finding(json.decode(exact)?, "stats", id())?.finding == null
  let missing = fixture().replace("\"failed\":100", with: "\"failed\":10").replace("\"cpuStdErrMs\":0.1", with: "\"cpuStdErrMs\":null")
  assert rollout.finding(json.decode(missing)?, "stats", id())?.finding == null
  let zero = fixture().replace("\"requests\":1000", with: "\"requests\":0").replace("\"failed\":100", with: "\"failed\":0").replace("\"failed\":10", with: "\"failed\":0")
  assert rollout.finding(json.decode(zero)?, "stats", id())?.finding == null
  let initial_edge = fixture().replace("\"failed\":100", with: "\"failed\":10").replace("\"cpuStdErrMs\":0.1", with: "\"cpuStdErrMs\":1").replace("\"cpuMeanMs\":5", with: "\"cpuMeanMs\":4")
  let edge = initial_edge.replace("\"cpuMeanMs\":2,\"cpuStdErrMs\":1", with: "\"cpuMeanMs\":2,\"cpuStdErrMs\":0")
  assert rollout.finding(json.decode(edge)?, "stats", id())?.finding == null
  pair(edge)
  pair(edge.replace("\"cpuMeanMs\":4", with: "\"cpuMeanMs\":4.001"))
}

test rejects_malformed_and_over_limit {
  let body = fixture()
  let cases = [body.replace("\"state\":\"measured\"", with: "\"state\":\"other\""), body.replace("\"introduced\":true", with: "\"introduced\":null"), body.replace("\"baselineMs\":3600000", with: "\"baselineMs\":-1"), body.replace("\"failed\":100", with: "\"failed\":1001"), body.replace("\"requests\":1000", with: "\"requests\":1000000000001"), body.replace("\"cpuMeanMs\":5", with: "\"cpuMeanMs\":-1"), body.replace("\"p95WallMs\":2", with: "\"p95WallMs\":\"bad\""), body.replace("\"stage\":\"worker\"", with: "\"stage\":\"other\"")]
  for candidate in cases {
    if let Ok(value) = json.decode(candidate) { assert rollout.finding(value, "stats", id()) is Err(_) }
  }
  assert rollout.finding(json.decode(body)?, "stats", "other") is Err(_)
  assert rollout.finding(json.decode(body)?, "bad service", id()) is Err(_)
  let many = ["\"new\"" for _ in range(5)].join(",")
  assert rollout.finding(json.decode(body.replace("\"introduced\":[\"new\"]", with: "\"introduced\":[" + many + "]"))?, "stats", id()) is Err(_)
  let issues = [issue() for _ in range(51)].join(",")
  assert rollout.finding(json.decode(body.replace("\"newIssues\":[]", with: "\"newIssues\":[" + issues + "]"))?, "stats", id()) is Err(_)
  let route = r"""{"stage":"worker","label":"x","versions":[]}"""
  let routes = [route for _ in range(21)].join(",")
  let no_routes = body[..body.split("\"routes\":")[0].byte_len()] + "\"routes\":[" + routes + "]}"
  assert rollout.finding(json.decode(no_routes)?, "stats", id()) is Err(_)
  assert rollout.finding(json.decode(body.replace("\"previousRolloutId\":null,", with: ""))?, "stats", id()) is Err(_)
  assert rollout.finding(json.decode(body.replace("\"p50WallMs\":1", with: "\"p50WallMs\":\"bad\""))?, "stats", id()) is Err(_)
  let version = r"""{"version":"old","label":null,"introduced":false,"requests":1,"failed":0}"""
  let versions = [version for _ in range(9)].join(",")
  let start = body.split("\"versions\":[")[0]
  let oversized = start + "\"versions\":[" + versions + "],\"routes\":[]}"
  assert rollout.finding(json.decode(oversized)?, "stats", id()) is Err(_)
  let sampled = body[..body.byte_len() - 1] + ",\"sampling\":{\"keepPerMillion\":1000001,\"kept\":1,\"observed\":1}}"
  assert rollout.finding(json.decode(sampled)?, "stats", id()) is Err(_)
}

test multiple_findings_deduplicate_identities {
  let first = rollout.finding(json.decode(fixture())?, "stats", id())?.finding
  guard let finding = first else { fail "expected finding" }
  let output = rollout.render(rollout.window("3h", "24h", 1700018000000)?, [rollout.Checked("stats", 2)], [finding, finding], [id(), id()])?
  assert output.identities.get("versionIds")?.require(List[Str])? == ["new"]
  assert output.identities.get("deploymentIds")?.require(List[Str])? == [id(), id()]
  assert output.exit == 8
  let window = rollout.window("3h", "24h", 1700018000000)?
  assert rollout.render(window, [rollout.Checked("stats", 1001)], [], []) is Err(_)
  assert rollout.render(window, [rollout.Checked("bad service", 1)], [], []) is Err(_)
  assert rollout.render(window, [], [], ["unsafe id"]) is Err(_)
  assert rollout.render(window, [], [], [id() for _ in range(1001)]) is Err(_)
}

test malformed_matches_oracle {
  let body = fixture()
  for candidate in [body.replace("\"state\":\"measured\"", with: "\"state\":\"unknown\""), body.replace("\"stage\":\"worker\"", with: "\"stage\":\"invalid\""), body.replace("\"p50CpuMs\":2", with: "\"p50CpuMs\":-1"), body.replace("\"previousRolloutId\":null,", with: "")] {
    assert !node(candidate)?.get("ok")?.require(Bool)?
    assert rollout.finding(json.decode(candidate)?, "stats", id()) is Err(_)
  }
}
