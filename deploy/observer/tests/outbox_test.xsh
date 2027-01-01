const ORACLE = r"""import { Outbox } from './deploy/observer/observer.mjs';
try { const box = new Outbox(process.argv[1]); console.log(JSON.stringify({ok:true, open:[...box.open], pending:box.pending.map(({id,at,condition,transition})=>({id,at,condition,transition}))})); }
catch { console.log(JSON.stringify({ok:false, open:[], pending:[]})); }"""
const A = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
const B = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
const C = "cccccccc-cccc-cccc-cccc-cccccccccccc"
const DATE = "2024-01-01T00:00:00.123Z"
type Pending = {id: Str, at: Str, condition: Str, transition: Str}
type Expected = {ok: Bool, open: List[Str], pending: List[Pending]}
type Snapshot = {open: List[Str], pending: List[Pending]}

pure alert(id: Str, condition: Str, transition: Str, at = DATE) -> Result[Str, Error] {
  json.encode({id, at, condition, transition, delivery: "pending", extra: "private-fixture"})
}
pure plain(condition: Str, transition: Str) -> Result[Str, Error] {
  json.encode({condition, transition, delivery: "unconfigured"})
}
pure receipt(id: Str, at = DATE) -> Result[Str, Error] { json.encode({id, at}) }

proc compare(dir: Path, alerts: Str, receipts: Str, reject_supported = false) {
  let alert_file = dir / "alerts.jsonl"
  let receipt_file = dir / "runner-delivered.jsonl"
  alert_file.write(alerts)
  receipt_file.write(receipts)
  let oracle = run.capture --text --timeout=5s node --input-type=module -e $ORACLE $dir
  assert oracle.status.ok
  let expected = json.decode(oracle.stdout)?.require(Expected)?
  let actual = run.capture --text --timeout=5s xsh deploy/observer/outbox.xsh -- $dir
  if expected.ok and !reject_supported {
    assert actual.status.ok
    let result = json.decode(actual.stdout)?.require(Snapshot)?
    assert result.open == expected.open
    assert result.pending == expected.pending
    assert !("private-fixture" in actual.stdout)
  } else {
    if reject_supported { assert expected.ok }
    assert !actual.status.ok
    assert actual.stdout == ""
    assert !("private-fixture" in actual.stderr)
  }
  assert alert_file.read_text()? == alerts
  assert receipt_file.read_text()? == receipts
}

test offline_outbox_node_reconstruction [fs, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "outbox")?
  let missing_node = run.capture --text --timeout=5s node --input-type=module -e $ORACLE $dir
  let missing_xsh = run.capture --text --timeout=5s xsh deploy/observer/outbox.xsh -- $dir
  assert missing_node.status.ok and missing_xsh.status.ok
  assert json.decode(missing_node.stdout)?.require(Expected)?.ok
  let empty = json.decode(missing_xsh.stdout)?.require(Snapshot)?
  assert empty.open.is_empty() and empty.pending.is_empty()

  let one = alert(A, "smolrunners", "open")?
  let two = alert(B, "smolrunners", "resolve")?
  let three = alert(C, "smolrunners-worker", "open")?
  let health = plain("health", "open")?
  let close_health = plain("health", "resolve")?
  let alerts = [health, one, one, two, three, close_health, health].join("\n") + "\n"
  compare(dir, alerts, "")
  compare(dir, alerts, receipt(A)? + "\n")
  compare(dir, alerts, [receipt(B)?, receipt(B)?, receipt(C)?].join("\n") + "\n")
  compare(dir, "\n" + one + "\n\n", "\n")
  compare(dir, "", "")
  compare(dir, one, "")
  compare(dir, one + "\n", receipt(A)?)
  compare(dir, "{not json}\n", "")
  compare(dir, "null\n", "")
  compare(dir, "{\"condition\":\"health\",\"transition\":\"open\"}\n", "")
  compare(dir, one + "\n", "null\n")
  compare(dir, one + "\n", "{}\n")
  compare(dir, one + "\n", receipt(A, at: "bad")? + "\n")
  compare(dir, alert(A, "health", "open")? + "\n", "")
  compare(dir, alert(A, "private-fixture", "open")? + "\n", "")
  compare(dir, "{private-fixture}\n", "")
  compare(dir, alert(A, "smolrunners-worker-other", "open")? + "\n", "")
  compare(dir, alert(A, "smolrunners", "other")? + "\n", "")
  compare(dir, alert("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", "smolrunners", "open")? + "\n", "")
  compare(dir, alert(A, "smolrunners", "open", at: "bad")? + "\n", "")
  compare(dir, one + "\n", receipt(A, at: "2024-01-01T00:00:00.12xZ")? + "\n")
  compare(dir, alert(A, "smolrunners", "open", at: "2024-02-29T23:59:59.999Z")? + "\n", "")
  compare(dir, one + "\n", "{\"id\":\"" + A + "\",\"at\":\"" + DATE + "\",\"extra\":true}\n")
  compare(dir, alert(A, "smolrunners", "open", at: "2024-01-01T01:00:00+01:00")? + "\n", "", reject_supported: true)
  compare(dir, alert(A, "smolrunners", "open", at: "2024-02-30T00:00:00.000Z")? + "\n", "", reject_supported: true)
  compare(dir, "{\"condition\":\"other\",\"condition\":\"health\",\"transition\":\"open\",\"delivery\":\"unconfigured\"}\n", "", reject_supported: true)
}

test outbox_refuses_linked_journals [fs, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "outbox-links")?
  let target = dir / "other"
  for name in ["alerts.jsonl", "runner-delivered.jsonl"] {
    let journal = dir / name
    journal.symlink(to: target)
    for present in [false, true] {
      if present { target.write("") }
      let result = run.capture --text --timeout=5s xsh deploy/observer/outbox.xsh -- $dir
      assert !result.status.ok
      assert result.stdout == ""
      assert "invalid or unreadable outbox" in result.stderr
      if present { target.unlink() }
    }
    journal.unlink()
  }
}

test outbox_bounded_input [fs, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "outbox-limit")?
  let row = plain("health", "open")? + "\n"
  compare(dir, row.repeat(10000)?, "")
  compare(dir, row.repeat(10001)?, "", reject_supported: true)
  let prefix = "{\"condition\":\"health\",\"transition\":\"open\",\"delivery\":\"unconfigured\",\"extra\":\""
  let suffix = "\"}\n"
  let pad = "x".repeat(4194304 - prefix.byte_len() - suffix.byte_len())?
  compare(dir, prefix + pad + suffix, "")
  compare(dir, prefix + pad + "x" + suffix, "", reject_supported: true)
  compare(dir, "", " ".repeat(4194304)? + receipt(A)? + "\n", reject_supported: true)
}
