const ORACLE = r"""
import {readFileSync} from 'node:fs';
const cases = JSON.parse(readFileSync(process.argv[1], 'utf8'));
process.argv[1] = './deploy/observer/runner-health.xsh';
const {parseServices, parseTargets, parseContentTargets} = await import('./deploy/observer/observer.mjs');
const out = cases.map(({kind, present, value}) => {
  try {
    const input = present ? value : undefined;
    let parsed;
    if (kind === 'service') parsed = parseServices(input);
    else if (kind === 'http') parsed = parseTargets(input, 'http').map(([name, url]) => ({name, url}));
    else if (kind === 'tcp') parsed = parseTargets(input, 'tcp').map(([name, {host, port}]) => ({name, host, port}));
    else parsed = parseContentTargets(input).map(({name, url, path, resolve, sha256 = null, intervalS = null}) => ({name, url, path, resolve, sha256, intervalS}));
    return {ok: true, value: parsed};
  } catch { return {ok: false, value: null}; }
});
console.log(JSON.stringify(out));
"""

const CHILD = r"""
use targets
use incident
type Case = {kind: Str, present: Bool, value: Any?}
type Outcome = {ok: Bool, value: Any?}
proc parse(item: Case) -> Result[Any?, Error] {
  var input: Str? = null
  if item.present { input = item.value.require(Str)? }
  let output = match item.kind {
    "service" => json.encode(incident.parse_services(input)?)?,
    "http" => json.encode(targets.parse_http(input)?)?,
    "tcp" => json.encode(targets.parse_tcp(input)?)?,
    "content" => json.encode(targets.parse_content(input ?? "")?)?,
    else => { fail "unknown test kind" },
  }
  json.decode(output)?.require(Any?)?
}
cli main(file: Path) {
  let cases = json.decode(file.read_text()?)?.require(List[Case])?
  var out: List[Outcome] = []
  for item in cases {
    match parse(item) {
      Ok(value) => { out += [Outcome(ok: true, value:)] }
      Err(_) => { out += [Outcome(ok: false, value: null)] }
    }
  }
  print (json.encode(out)?)
}
"""
const COMPARE = r"""
import {readFileSync} from 'node:fs';
import {isDeepStrictEqual} from 'node:util';
const actual = JSON.parse(readFileSync(process.argv[1], 'utf8'));
const expected = JSON.parse(readFileSync(process.argv[2], 'utf8'));
actual.pop(); expected.pop();
if (!isDeepStrictEqual(actual, expected)) process.exit(1);
"""

type Case = {kind: Str, present: Bool, value: Any?}
type Outcome = {ok: Bool, value: Any?}

test target_configuration_matches_node_offline {
  with root = fs.tempdir_in(p".work/tmp")? {
    let _ = module.load(p"deploy/observer/targets.xsh")?
    root.write(p"targets.xsh", p"deploy/observer/targets.xsh".read_text()?)
    root.write(p"incident.xsh", p"deploy/observer/incident.xsh".read_text()?)
    root.write(p"child.xsh", CHILD)
    let input = r"""[
      {"kind":"service","present":false,"value":null}, {"kind":"service","present":true,"value":"a,stuff-2"},
      {"kind":"service","present":true,"value":""}, {"kind":"service","present":true,"value":"a,a"}, {"kind":"service","present":true,"value":"A"},
      {"kind":"service","present":true,"value":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}, {"kind":"service","present":true,"value":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
      {"kind":"service","present":true,"value":3}, {"kind":"service","present":true,"value":null},
      {"kind":"http","present":false,"value":null}, {"kind":"http","present":true,"value":"a=https://EXAMPLE.test:443/a?x=1&b=2,b=http://x.test"},
      {"kind":"http","present":true,"value":""}, {"kind":"http","present":true,"value":"hosts=https://x.test"},
      {"kind":"http","present":true,"value":"health=https://x.test"}, {"kind":"http","present":true,"value":"smolrunners=https://x.test"},
      {"kind":"http","present":true,"value":"a=https://x,a=https://y"}, {"kind":"http","present":true,"value":"A=https://x"},
      {"kind":"http","present":true,"value":"a=ftp://x"}, {"kind":"http","present":true,"value":"a=not-url"}, {"kind":"http","present":true,"value":false},
      {"kind":"tcp","present":false,"value":null}, {"kind":"tcp","present":true,"value":"a=example:1,b=[::1]:65535,c=host:00001"},
      {"kind":"tcp","present":true,"value":"a=:12"}, {"kind":"tcp","present":true,"value":"a=x:0"}, {"kind":"tcp","present":true,"value":"a=x:65536"},
      {"kind":"tcp","present":true,"value":"a=x:123456"}, {"kind":"tcp","present":true,"value":"a=x:no"}, {"kind":"tcp","present":true,"value":"health=x:1"},
      {"kind":"content","present":true,"value":"[]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a.test\",\"url\":\"HTTPS://EXAMPLE.TEST:443/a/../b\",\"path\":\"direct\",\"resolve\":\"999.2.3.4\",\"intervalS\":0.5}]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a\",\"url\":\"https://x\",\"path\":\"direct\",\"resolve\":\"1.2.3.4\",\"intervalS\":300}]"},
      {"kind":"content","present":true,"value":"{}"}, {"kind":"content","present":true,"value":"[null]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"A\",\"url\":\"https://x\",\"path\":\"direct\",\"resolve\":\"1.2.3.4\"}]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a\",\"url\":\"https://x\",\"path\":\"direct\",\"resolve\":\"1.2.3.4\"},{\"name\":\"a\",\"url\":\"https://x\",\"path\":\"direct\",\"resolve\":\"1.2.3.4\"}]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a\",\"url\":\"ftp://x\",\"path\":\"direct\",\"resolve\":\"1.2.3.4\"}]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a\",\"url\":\"https://x\",\"path\":\"direct\",\"resolve\":\"1.2.3.4\",\"sha256\":null}]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a\",\"url\":\"https://x\",\"path\":\"direct\",\"resolve\":\"1.2.3.4\",\"intervalS\":0}]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a\",\"url\":\"https://x\",\"path\":\"direct\",\"resolve\":\"1.2.3.4\",\"intervalS\":null}]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a\",\"url\":\"https://x\",\"path\":\"proxy\",\"resolve\":\"1.2.3.4\"}]"},
      {"kind":"content","present":true,"value":"[{\"name\":\"a\",\"url\":\"https://x\",\"path\":\"direct\",\"resolve\":\"1.2.3\"}]"}
    ]"""
    var cases = json.decode(input)?.require(List[Case])?
    cases += [Case(kind: "content", present: true, value: p"deploy/observer/stuff-content.json".read_text()?)]
    cases += [Case(kind: "http", present: true, value: "a=https://example.test/a^b")]
    root.write(p"cases.json", json.encode(cases)?)
    let dir = root.host_path()?
    let expected = run.capture --text --timeout=10s node --input-type=module -e $ORACLE (dir / "cases.json")
    let actual = run.capture --text --timeout=10s xsh (dir / "child.xsh") -- (dir / "cases.json")
    assert expected.status.ok, expected.stderr
    assert actual.status.ok, actual.stderr
    let observed = json.decode(actual.stdout)?.require(List[Outcome])?
    let control = json.decode(expected.stdout)?.require(List[Outcome])?
    assert observed.len() == cases.len() and control.len() == cases.len()
    root.write(p"actual.json", actual.stdout)
    root.write(p"expected.json", expected.stdout)
    let compared = run.capture --text --timeout=5s node --input-type=module -e $COMPARE (dir / "actual.json") (dir / "expected.json")
    assert compared.status.ok
    assert control[-1].ok and !observed[-1].ok
    assert observed[0].ok and observed[1].ok and !observed[2].ok
    assert observed[9].ok and observed[10].ok and !observed[11].ok
    assert observed[-2].ok
  }
}
