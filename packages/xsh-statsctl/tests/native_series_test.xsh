use native_series

type RenderCase = {id: Str, body: Str, generator: Str, text: Str, payload: Str, payload_sha256: Str, payload_bytes: Int}
type ErrorCase = {body: Str, error: Str}
type SeriesFixture = {render_cases: List[RenderCase], error_cases: List[ErrorCase], families: List[Str]}

proc full_day_body() -> Result[Str, Error] {
  var names: List[Str] = ["installation", "observe:stats", "metrics:infra"]
  for i in range(14) { names += [f"observe:service-{i}"] }
  let quoted = ["\"" + name + "\"" for name in names]
  var points: List[Str] = []
  for i in range(8640) {
    let identity = if i < 4320 { 0 } else { 1 }
    let at = 1700000000000 + i * 10000
    var fields: List[Str] = []
    for j in range(names.len()) {
      fields += [quoted[j] + ":" + f"{123456789 + i + j}"]
    }
    points += [f"""{{"atMs":{at},"identity":{identity},"value":{{{fields.join(",")}}}}}"""]
  }
  let identities = r"""[{"release":"release-a","sourceCommit":"abcdef0","node":"v26.13.1","processStartMs":1699999990000},{"release":"release-b","sourceCommit":"abcdef1","node":"v26.13.1","processStartMs":1700043190000}]"""
  Ok(f"""{{"family":"sqlite_main_bytes","fromMs":1700000000000,"toMs":1700086400000,"identities":{identities},"points":[{points.join(",")}]}}""")
}

proc pair(item: RenderCase) {
  let body = if item.generator == "full_day" { full_day_body()? } else { item.body }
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
    let text = run.text xsh $script -- $body_path text
    if text != item.text { test.fail(f"{item.id}: XSH text mismatch") }
    let output = run.text xsh $script -- $body_path json
    if item.payload_sha256 != "" {
      let canonical = output.trim_end()
      assert hash.sha256(bytes.from_text(canonical)).hex() == item.payload_sha256, f"{item.id} payload hash"
      assert canonical.byte_len() == item.payload_bytes, f"{item.id} payload length"
    } else {
      let actual = json.decode(output)?
      let expected = json.decode(item.payload)?
      assert json.encode(actual)? == json.encode(expected)?, item.id
    }
  }
}

test native_series_rendering_matches_recorded_fixtures {
  let fixture = json.read(p"tests/fixtures/native_series.json")?.require(SeriesFixture)?
  for item in fixture.render_cases { pair(item) }
}

test unknown_identity_and_schema_fields_fail_closed {
  let base = r"""{"family":"rss_bytes","fromMs":0,"toMs":1,"identities":[IDENTITY],"points":[{"atMs":0,"identity":0,"value":1}]}"""
  for identity in ["{\"unexpected\":1}", "{\"schemas\":{\"unexpected\":1}}", "{\"schemas\":{\"installation\":[]}}"] {
    assert native_series.render(base.replace("IDENTITY", with: identity), true) is Err(_)
  }
  assert native_series.render(base.replace("IDENTITY", with: "{}").replace("rss_bytes", with: "unknown"), true) is Err(_)
}

test decoder_errors_keep_recorded_messages {
  let fixture = json.read(p"tests/fixtures/native_series.json")?.require(SeriesFixture)?
  for item in fixture.error_cases {
    let actual = native_series.render(item.body, true)
    if item.error == "accepted" {
      assert actual is Err(_), item.body
    } else if let Err(error) = actual {
      assert error.message == item.error, item.body
    } else {
      test.fail(f"accepted invalid series: {item.body}")
    }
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
