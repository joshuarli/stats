use deploy.observer.hosts-check as hosts_check

const ORACLE = r"""
import {writeFileSync} from 'node:fs';
import {resolve} from 'node:path';
const dir = process.argv[1];
const envelope = n => { const prefix = '{"payload":{"hosts":[]},"value":"'; const suffix = '"}'; return prefix + 'x'.repeat(n - prefix.length - suffix.length) + suffix; };
const cases = [
  {body: JSON.stringify({payload:{hosts:[{name:'fresh'}]}}), code:0},
  {body: JSON.stringify({payload:{hosts:[]}, extra:'evidence'}), code:7},
  {body: JSON.stringify({payload:{hosts:null}}), code:0},
  {body: 'null', code:0}, {body:'{', code:0},
  {body: JSON.stringify({payload:{hosts:[]}, value:'x'.repeat(65536)}), code:0},
  {body: envelope(65536), code:0}, {body: envelope(65537), code:0},
  {body: JSON.stringify({payload:{hosts:[]}, value:'é'.repeat(30000)}), code:0},
  {body: JSON.stringify({payload:{hosts:[]}, value:'😀'.repeat(33000)}), code:0},
];
writeFileSync(resolve(dir,'cases.json'), JSON.stringify(cases));
writeFileSync(resolve(dir,'statsctl.mjs'), 'export async function main(a,{io}) { const x=globalThis.fixture; io.stdout(x.body); return x.code; }');
writeFileSync(resolve(dir,'child'), `#!/usr/bin/env node
import * as fs from 'node:fs';
import {spawn} from 'node:child_process';
const args = process.argv.slice(2);
if (args[0] !== 'check' || args[1] !== 'hosts' || args[2] !== '--hosts' || args[4] !== '--json') process.exit(90);
const mode = args[3];
if (mode === 'hang') { spawn(process.execPath, ['-e', 'setTimeout(()=>require("node:fs").writeFileSync(process.argv[1],"survived"),600)', process.env.MARKER], {stdio:'ignore'}); setTimeout(()=>{},3000); }
else { const x=JSON.parse(fs.readFileSync(process.env.CASES,'utf8'))[Number(mode)]; process.stdout.write(x.body,()=>process.exit(x.code)); }
`, {mode:0o755});
process.argv[1] = './deploy/observer/runner-health.xsh';
const {hostsCheck} = await import('./deploy/observer/observer.mjs');
const out = [];
for (const x of cases) { globalThis.fixture = x; out.push(await hostsCheck(resolve(dir,'statsctl'),'fixture')); }
writeFileSync(resolve(dir,'expected.json'), JSON.stringify(out));
"""

test compare_hosts_check_with_node [fs, process, env, time, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let prepared = run.capture --text --timeout=10s node --input-type=module -e $ORACLE $dir
  assert prepared.status.ok
  let expected = json.read(dir / "expected.json")?.require(List[Any])?
  var actual: List[Map[Any]] = []
  env ({CASES: (dir / "cases.json").display(), MARKER: (dir / "marker").display()}) {
    let probe = process.capture(process.command_argv(dir / "child", [(dir / "child").display(), "check", "hosts", "--hosts", "0", "--json"], timeout: 5s))?
    assert probe.status.ok, (probe.stderr as Str)
    for i in range(expected.len()) {
      let item = hosts_check.check(dir / "child", f"{i}", 5s)?
      actual += [item.wire]
    }
    let control = hosts_check.check(dir / "child", "hang", 1s)?
    assert !control.ok and (dir / "marker").read_text()? == "survived"
    (dir / "marker").remove()?
    let timed = hosts_check.check(dir / "child", "hang", 150ms)?
    assert !timed.ok and timed.wire.len() == 1
    time.sleep(1s)
    assert ! (dir / "marker").exists()?
  }
  assert json.decode(json.encode(actual)?)? == json.decode(json.encode(expected)?)?
  let absent = hosts_check.check(dir / "missing", "x", 1s)?
  assert !absent.ok and absent.wire.len() == 1
}
