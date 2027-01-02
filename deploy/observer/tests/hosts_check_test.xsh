use hosts-check as hosts_check

# Expected observations were recorded once from observer.mjs hostsCheck under
# Node 26.13.1 before the Node implementation was deleted. No Node runs here.
const CHILD = r"""#!/usr/bin/env xsh
let mode = args[3]
if mode == "hang" {
  let marker = env.get("MARKER") ?? ""
  let helper = spawn process.command_argv("sh", ["sh", "-c", "sleep 2; printf survived > \"$MARKER\""], same_group: true)?
  time.sleep(3s)
  exit 0
}
let cases_file = env.get("CASES") ?? ""
let cases = json.read(fp"{cases_file}")?.require(List[Map[Any]])?
let item = cases[mode as Int]?
io.write_stdout(item.get("body")?.require(Str)?)?
io.flush_stdout()?
exit item.get("code")?.require(Int)?
"""

pure envelope(prefix: Str, suffix: Str, n: Int) -> Result[Str, Error] {
  let pad = n - prefix.byte_len() - suffix.byte_len()
  Ok(prefix + ("x".repeat(pad)?) + suffix)
}

proc cases_json() -> Result[Str, Error] {
  let prefix = "{\"payload\":{\"hosts\":[]},\"value\":\""
  let suffix = "\"}"
  let cases = [
    {body: json.encode({payload: {hosts: [{name: "fresh"}]}})?, code: 0},
    {body: json.encode({payload: {hosts: []}, extra: "evidence"})?, code: 7},
    {body: json.encode({payload: {hosts: null}})?, code: 0},
    {body: "null", code: 0},
    {body: "{", code: 0},
    {body: json.encode({payload: {hosts: []}, value: "x".repeat(65536)?})?, code: 0},
    {body: envelope(prefix, suffix, 65536)?, code: 0},
    {body: envelope(prefix, suffix, 65537)?, code: 0},
    {body: json.encode({payload: {hosts: []}, value: "é".repeat(30000)?})?, code: 0},
    {body: json.encode({payload: {hosts: []}, value: "😀".repeat(33000)?})?, code: 0},
  ]
  Ok(json.encode(cases)?)
}

test compare_hosts_check_with_recorded_node_observations [fs, process, env, time, error] {
  let root = fs.tempdir_in(p".work/tmp")?
  let dir = root.host_path()?
  let cases = cases_json()?
  (dir / "cases.json").write(cases)
  let child = dir / "child"
  child.write(CHILD, mode: 0o755)
  let expected = json.read(p"deploy/observer/tests/fixtures/hosts_check.json")?.require(List[Map[Any]])?
  assert expected.len() == 10
  let marker = dir / "marker"
  env ({CASES: (dir / "cases.json").display(), MARKER: marker.display()}) {
    let probe = process.capture(process.command_argv(child, [child, "check", "hosts", "--hosts", "0", "--json"], timeout: 5s))?
    assert probe.status.ok, probe.stderr as Str
    for index in range(expected.len()) {
      let item = hosts_check.check(child, f"{index}", 5s)?
      assert json.encode(item.wire)? == json.encode(expected[index])?, f"host check case {index}"
    }
    let control = hosts_check.check(child, "hang", 5s)?
    assert !control.ok and marker.read_text()? == "survived"
    marker.remove()
    let timed = hosts_check.check(child, "hang", 1s)?
    assert !timed.ok and timed.wire.len() == 1
    time.sleep(2s)
    assert !marker.exists()?
  }
  let absent = hosts_check.check(dir / "missing", "x", 1s)?
  assert !absent.ok and absent.wire.len() == 1
}
