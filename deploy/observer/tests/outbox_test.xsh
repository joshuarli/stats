# Expected reconstruction outcomes were recorded once from observer.mjs Outbox
# under Node 26.13.1 before the Node implementation was deleted. No Node runs here.
const A = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
const B = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
const C = "cccccccc-cccc-cccc-cccc-cccccccccccc"
const DATE = "2024-01-01T00:00:00.123Z"
type Pending = {id: Str, at: Str, condition: Str, transition: Str}
type Expected = {ok: Bool, open: List[Str], pending: List[Pending]}
type Snapshot = {open: List[Str], pending: List[Pending]}
type TestCase = {alerts: Str, receipts: Str, reject: Bool}

pure alert(id: Str, condition: Str, transition: Str, at = DATE) -> Result[Str, Error] {
  json.encode({id: id, at: at, condition: condition, transition: transition, delivery: "pending", extra: "private-fixture"})
}
pure plain(condition: Str, transition: Str) -> Result[Str, Error] {
  json.encode({condition: condition, transition: transition, delivery: "unconfigured"})
}
pure receipt(id: Str, at = DATE) -> Result[Str, Error] { json.encode({id: id, at: at}) }

test offline_outbox_reconstruction [fs, process, time, error] { |ctx|
  let dir = test.temp_dir(ctx, name: "outbox")?
  let expected_all = json.read(p"deploy/observer/tests/fixtures/outbox.json")?.require(List[Expected])?
  let missing_xsh = run.capture --text --timeout=5s xsh deploy/observer/outbox.xsh -- $dir
  assert missing_xsh.status.ok
  let empty = json.decode(missing_xsh.stdout)?.require(Snapshot)?
  assert empty.open.is_empty() and empty.pending.is_empty()

  let one = alert(A, "smolrunners", "open")?
  let two = alert(B, "smolrunners", "resolve")?
  let three = alert(C, "smolrunners-worker", "open")?
  let health = plain("health", "open")?
  let close_health = plain("health", "resolve")?
  let alerts = [health, one, one, two, three, close_health, health].join("\n") + "\n"
  let row = plain("health", "open")? + "\n"
  let prefix = "{\"condition\":\"health\",\"transition\":\"open\",\"delivery\":\"unconfigured\",\"extra\":\""
  let suffix = "\"}\n"
  let pad = "x".repeat(4194304 - prefix.byte_len() - suffix.byte_len())?
  let cases: List[TestCase] = [
    {alerts: alerts, receipts: "", reject: false},
    {alerts: alerts, receipts: receipt(A)? + "\n", reject: false},
    {alerts: alerts, receipts: [receipt(B)?, receipt(B)?, receipt(C)?].join("\n") + "\n", reject: false},
    {alerts: "\n" + one + "\n\n", receipts: "\n", reject: false},
    {alerts: "", receipts: "", reject: false},
    {alerts: one, receipts: "", reject: false},
    {alerts: one + "\n", receipts: receipt(A)?, reject: false},
    {alerts: "{not json}\n", receipts: "", reject: false},
    {alerts: "null\n", receipts: "", reject: false},
    {alerts: "{\"condition\":\"health\",\"transition\":\"open\"}\n", receipts: "", reject: false},
    {alerts: one + "\n", receipts: "null\n", reject: false},
    {alerts: one + "\n", receipts: "{}\n", reject: false},
    {alerts: one + "\n", receipts: receipt(A, at: "bad")? + "\n", reject: false},
    {alerts: alert(A, "health", "open")? + "\n", receipts: "", reject: false},
    {alerts: alert(A, "private-fixture", "open")? + "\n", receipts: "", reject: false},
    {alerts: "{private-fixture}\n", receipts: "", reject: false},
    {alerts: alert(A, "smolrunners-worker-other", "open")? + "\n", receipts: "", reject: false},
    {alerts: alert(A, "smolrunners", "other")? + "\n", receipts: "", reject: false},
    {alerts: alert("AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", "smolrunners", "open")? + "\n", receipts: "", reject: false},
    {alerts: alert(A, "smolrunners", "open", at: "bad")? + "\n", receipts: "", reject: false},
    {alerts: one + "\n", receipts: receipt(A, at: "2024-01-01T00:00:00.12xZ")? + "\n", reject: false},
    {alerts: alert(A, "smolrunners", "open", at: "2024-02-29T23:59:59.999Z")? + "\n", receipts: "", reject: false},
    {alerts: one + "\n", receipts: "{\"id\":\"" + A + "\",\"at\":\"" + DATE + "\",\"extra\":true}\n", reject: false},
    {alerts: alert(A, "smolrunners", "open", at: "2024-01-01T01:00:00+01:00")? + "\n", receipts: "", reject: true},
    {alerts: alert(A, "smolrunners", "open", at: "2024-02-30T00:00:00.000Z")? + "\n", receipts: "", reject: true},
    {alerts: "{\"condition\":\"other\",\"condition\":\"health\",\"transition\":\"open\",\"delivery\":\"unconfigured\"}\n", receipts: "", reject: true},
    {alerts: row.repeat(10000)?, receipts: "", reject: false},
    {alerts: row.repeat(10001)?, receipts: "", reject: false},
    {alerts: prefix + pad + suffix, receipts: "", reject: false},
    {alerts: prefix + pad + "x" + suffix, receipts: "", reject: false},
    {alerts: "", receipts: " ".repeat(4194304)? + receipt(A)? + "\n", reject: false},
  ]
  assert expected_all.len() == cases.len()
  let alert_file = dir / "alerts.jsonl"
  let receipt_file = dir / "runner-delivered.jsonl"
  for index in range(cases.len()) {
    let item = cases[index]
    let expected = expected_all[index]
    alert_file.write(item.alerts)
    receipt_file.write(item.receipts)
    let actual = run.capture --text --timeout=5s xsh deploy/observer/outbox.xsh -- $dir
    if expected.ok and !item.reject {
      assert actual.status.ok
      let result = json.decode(actual.stdout)?.require(Snapshot)?
      assert result.open == expected.open
      assert result.pending == expected.pending
      assert !("private-fixture" in actual.stdout)
    } else {
      if item.reject { assert expected.ok }
      assert !actual.status.ok
      assert actual.stdout == ""
      assert !("private-fixture" in actual.stderr)
    }
    assert alert_file.read_text()? == item.alerts
    assert receipt_file.read_text()? == item.receipts
  }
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
