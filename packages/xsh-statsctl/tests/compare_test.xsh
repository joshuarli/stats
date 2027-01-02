use compare

pure fixture() -> Str {
  r"""{"deploymentId":"00000000-0000-4000-8000-000000000001","window":"1h","before":{"fromMs":1700000000000,"toMs":1700003600000},"after":{"fromMs":1700003900000,"toMs":1700007500000},"readyAtMs":1700007600000,"beforeInvocations":120,"afterInvocations":null,"spec":{"before":{"deploymentId":null,"versionIds":[],"fromMs":1700000000000,"toMs":1700003600000},"after":{"deploymentId":"00000000-0000-4000-8000-000000000001","versionIds":["version"],"fromMs":1700003900000,"toMs":1700007500000},"scope":{"operation":"host.history","workloadClass":"warm"},"measurementRevision":{"measurement":1,"observeFilter":2,"pricing":"p1"}},"reasons":["not ready"],"reasonCodes":["not-ready"],"deferredObjects":false,"analyticsInvocations":{"before":[{"atMs":1700000000000,"value":12.5}],"after":[]},"warnings":["warning"],"metrics":[{"metric":"cpu","label":"CPU","unit":"ms","before":1.25,"after":null,"delta":null,"deltaPercent":null,"verdict":"insufficient-data","reason":"missing","reasonCode":"application-gap","basis":"observed-work"}]}"""
}

proc node_control(body: Str, window: Str, requested: Str) -> Result[Map[Any], Error] {
  let source = r"""
import {compareCommand} from '../../cloudflare/src/cli/commands/compare.ts';
const [body, window, requested] = process.argv.slice(1);
const id = '00000000-0000-4000-8000-000000000001';
const history = {projectId:'stats',worker:'worker',enabled:true,sync:null,versions:[],deployments:[{id,atMs:1700000000000,source:'api',message:null,deferred:false,versions:[{id:'00000000-0000-4000-8000-000000000002',percentage:100}]}]};
const options = {project:'stats',deployment:requested,window};
const context = {option: name => options[name], http:{getJson:async (path, decode) => ({kind:'ok',value:decode(path.includes('?window=') ? JSON.parse(body) : history)})}};
try { const {result,text} = await compareCommand.execute(context); console.log(JSON.stringify({ok:true,payload:result.payload,windows:result.windows,identities:result.identities,text})); }
catch { console.log(JSON.stringify({ok:false})); }
"""
  let output = run.text node --experimental-strip-types --input-type=module -e $source $body $window $requested
  Ok(json.decode(output)?.require()?)
}

proc pair(body: Str, window: Str, requested: Str, valid: Bool) {
  let id = "00000000-0000-4000-8000-000000000001"
  let versions = if requested == "latest" { ["00000000-0000-4000-8000-000000000002"] } else { [] }
  let expected = node_control(body, window, requested)?
  assert expected.get("ok")?.require(Bool)? == valid
  let actual = compare.render(json.decode(body)?, requested, id, window, versions)
  if !valid { assert actual is Err(_); return }
  let result = actual?
  let output: Map[Any] = {ok: true, payload: result.payload, windows: result.windows, identities: result.identities, text: result.text}
  let got = json.encode(output)?
  let want = json.encode(expected)?
  if got != want { print f"actual: {got}\nexpected: {want}" }
  assert got == want
}

test node_compare_payload_text_and_latest {
  let id = "00000000-0000-4000-8000-000000000001"
  for requested in [id, "latest"] { pair(fixture(), "1h", requested, true) }
  let six = fixture().replace("\"window\":\"1h\"", with: "\"window\":\"6h\"").replace("1700003600000", with: "1700021600000").replace("1700007500000", with: "1700025500000")
  pair(six, "6h", id, true)
  let day = fixture().replace("\"window\":\"1h\"", with: "\"window\":\"24h\"").replace("1700003600000", with: "1700086400000").replace("1700007500000", with: "1700090300000")
  pair(day, "24h", id, true)
}

test malformed_comparisons_match_node {
  let id = "00000000-0000-4000-8000-000000000001"
  let body = fixture()
  let cases = [body.replace("\"window\":\"1h\"", with: "\"window\":\"6h\""), body.replace(id, with: "00000000-0000-4000-8000-000000000099"), body.replace("1700003600000", with: "1700003600001"), body.replace("\"value\":12.5", with: "\"value\":\"bad\""), body.replace("\"reasonCode\":\"application-gap\"", with: "\"reasonCode\":\"unknown\""), body.replace("\"basis\":\"observed-work\"", with: "\"basis\":null"), body.replace("\"measurement\":1", with: "\"measurement\":null"), body.replace("\"workloadClass\":\"warm\"", with: "\"workloadClass\":null"), body.replace("\"deferredObjects\":false", with: "\"deferredObjects\":0"), body.replace("\"reasonCodes\":[\"not-ready\"]", with: "\"reasonCodes\":[\"invented\"]"), body.replace("\"verdict\":\"insufficient-data\"", with: "\"verdict\":\"bad\"")]
  for candidate in cases {
    pair(candidate, "1h", id, false)
  }
  pair(body.replace("\"beforeInvocations\":120", with: "\"beforeInvocations\":\"bad\""), "1h", id, false)
}

test unsupported_numeric_precision_fails_closed {
  let id = "00000000-0000-4000-8000-000000000001"
  let body = fixture().replace("1.25", with: "1.23455")
  assert node_control(body, "1h", id)?.get("ok")?.require(Bool)?
  assert compare.render(json.decode(body)?, id, id, "1h", []) is Err(_)
  let huge = fixture().replace("\"measurement\":1", with: "\"measurement\":9007199254740993")
  assert compare.render(json.decode(huge)?, id, id, "1h", []) is Err(_)
}

test node_accepts_scopes_codes_and_exact_display_values {
  let id = "00000000-0000-4000-8000-000000000001"
  let body = fixture()
  for value in ["0", "-0.0001", "-1.125", "1.2345", "1.23456", "-1.23456", "0.00004", "99999999.25", "9007199254740991"] {
    pair(body.replace("1.25", with: value), "1h", id, true)
  }
  let codes = "\"reasonCodes\":[\"unsettled\",\"disabled\",\"not-ready\",\"expired\",\"truncated\",\"stale-history\",\"split\",\"baseline-missing\",\"baseline-split\",\"overlap\",\"invocations-missing\",\"invocations-floor\",\"route-mix\",\"no-data\"]"
  pair(body.replace("\"reasonCodes\":[\"not-ready\"]", with: codes), "1h", id, true)
  for operation in ["host.ingest", "collector.record"] {
    let replacement = "\"operation\":\"" + operation + "\",\"workloadClass\":null"
    pair(body.replace("\"operation\":\"host.history\",\"workloadClass\":\"warm\"", with: replacement), "1h", id, true)
  }
  pair(body.replace("\"operation\":\"host.history\"", with: "\"operation\":\"project.history\""), "1h", id, true)
  pair(body.replace("\"scope\":{\"operation\":\"host.history\",\"workloadClass\":\"warm\"}", with: "\"scope\":null"), "1h", id, true)
}

test malformed_boundaries_and_identity_metadata {
  let id = "00000000-0000-4000-8000-000000000001"
  let body = fixture()
  pair(body.replace("\"beforeInvocations\":120,", with: ""), "1h", id, false)
  pair(body.replace("\"scope\":{\"operation\":\"host.history\",\"workloadClass\":\"warm\"},", with: ""), "1h", id, false)
  pair(body.replace("\"deploymentId\":null,", with: ""), "1h", id, false)
  pair(body.replace("1700000000000", with: "-1"), "1h", id, false)
  pair(body.replace("\"pricing\":\"p1\"", with: "\"pricing\":\"" + "x".repeat(33)? + "\""), "1h", id, false)
  pair(body.replace("\"unit\":\"ms\"", with: "\"unit\":\"" + "😀".repeat(17)? + "\""), "1h", id, false)
  let decoded = json.decode(body)?
  assert compare.render(decoded, id, id, "6h", []) is Err(_)
  assert compare.render(decoded, "other", id, "1h", []) is Err(_)
  assert compare.render(decoded, "latest", id, "1h", []) is Err(_)
  assert compare.render(decoded, id, id, "1h", [id]) is Err(_)
  assert compare.render(decoded, "latest", id, "1h", ["bad"]) is Err(_)
  assert compare.render(decoded, "latest", id, "1h", [id, id]) is Err(_)
}

test metric_and_reason_limits_match_node {
  let id = "00000000-0000-4000-8000-000000000001"
  let body = fixture()
  let original = "{\"metric\":\"cpu\",\"label\":\"CPU\",\"unit\":\"ms\",\"before\":1.25,\"after\":null,\"delta\":null,\"deltaPercent\":null,\"verdict\":\"insufficient-data\",\"reason\":\"missing\",\"reasonCode\":\"application-gap\",\"basis\":\"observed-work\"}"
  let many = [original for _ in range(96)].join(",")
  pair(body.replace(original, with: many), "1h", id, true)
  pair(body.replace(original, with: many + "," + original), "1h", id, false)
  let reasons = ["\"x\"" for _ in range(20)].join(",")
  pair(body.replace("\"not ready\"", with: reasons), "1h", id, true)
  pair(body.replace("\"not ready\"", with: reasons + ",\"x\""), "1h", id, false)
}
