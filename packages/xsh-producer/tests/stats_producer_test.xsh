use stats_producer

type Manifest = {nowMs: Int, base: Map[Any], cases: List[Map[Any]]}

type Golden = {events: List[Map[Any]]}

type Body = {events: List[Map[Any]], producer: Map[Str]}

const NOW = 1793966400000
const HOST = "h_0123456789abcdef0123456789abcdef"
const TOKEN = "tok-4f9c2e7a-SECRET"

const EXPRESSED = ["eventId", "atMs", "operation", "outcome", "durationMs", "work", "release", "error"]

# The interface cannot express these, or load and batches refuse them: the tests below cover the last five.
const NOT_BUILT = [
  "not json",
  "root array",
  "empty events",
  "extra root field",
  "schema version",
  "event id type",
  "duration float",
  "trace invalid",
  "trace extra",
  "instance space",
  "instance long",
  "unknown event field",
  "error code type",
  "error extra",
  "error missing code",
  "error not object",
  "duplicate event id",
  "wrong service",
  "host space",
  "host long",
]

proc package() -> Result[Path, Error] { path.absolute(fs.cwd()?) }

proc fixtures() -> Result[Path, Error] { Ok(package()?.parent().parent() / "fixtures/observe-ingest") }

proc settings(dir: Path, changes: Map[Str] = {}) -> Result[Path, Error] {
  var fields: Map[Str] = {endpoint: "https://stats.test", service: "tansu", host: HOST, token: TOKEN}
  for {key, value} in changes { fields[key] = value }
  let file = dir / "stats.json"
  file.write(json.encode({key: value for {key, value} in fields if value != ""})?)?
  file.chmod(0o600)?
  Ok(file)
}

proc configured(dir: Path) -> Result[stats_producer.Config, Error] {
  let config = stats_producer.load(settings(dir)?)?
  if config == null { test.fail("the configuration was not read")? }
  Ok(config.require(stats_producer.Config)?)
}

# A Map is not a record, but its JSON can be read as one.
pure typed(fields: Map[Any]) -> Result[stats_producer.Operation, Error] {
  Ok(json.decode(json.encode(fields)?)?.require(stats_producer.Operation)?)
}

pure operation(changes: Map[Any] = {}) -> Result[stats_producer.Operation, Error] {
  let base: Map[Any] = {
    id: "e1",
    ended_ms: NOW - 1000,
    name: "job.run",
    outcome: "ok",
    duration_ms: 5,
    work: {bytes: 1},
    release: "r1",
    error_code: null,
  }
  var fields = base
  for {key, value} in changes { fields[key] = value }
  typed(fields)
}

# An event of the shared corpus as the operation that makes it, or null when no operation can.
pure from_wire(event: Map[Any]) -> stats_producer.Operation? {
  let failure = event.get("error") ?? null
  let code: Any = if failure == null { null } else { (failure.require(Map[Any]) ?? {}).get("code") ?? 0 }
  let fields: Map[Any] = {
    id: event.get("eventId") ?? null,
    ended_ms: event.get("atMs") ?? null,
    name: event.get("operation") ?? null,
    outcome: event.get("outcome") ?? null,
    duration_ms: event.get("durationMs") ?? null,
    work: event.get("work") ?? null,
    release: event.get("release") ?? null,
    error_code: code,
  }
  if let Ok(made) = typed(fields) { made } else { null }
}

pure event(id: Str, text: Str) -> stats_producer.Event { {id: id, json: text} }

pure only(events: List[stats_producer.Event]) -> Result[stats_producer.Batch, Error] {
  let made = stats_producer.batches(events)?
  Ok(made[0])
}

pure code_of(result: Result[stats_producer.Event, Error]) -> Str {
  match result {
    Ok(_) => ""
    Err(stats_producer.EventError.Refused {code, ..}) => code
    Err(_) => "another error"
  }
}

pure message(result: Result[stats_producer.Config?, Error]) -> Str {
  match result {
    Ok(_) => ""
    Err(failure) => failure.message
  }
}

test every_valid_fixture_event_is_built_as_it_is_written { |ctx|
  let config = configured(test.temp_dir(ctx)?)?
  var compared = 0
  for name in ["golden.json", "golden-error.json"] {
    for event in json.read(fixtures()? / name)?.require(Golden)?.events {
      var wanted = {key: value for {key, value} in event if key not in ["instance", "trace"]}
      wanted["host"] = HOST
      let built = stats_producer.build(config, from_wire(event).require(stats_producer.Operation)?, NOW)?
      assert json.decode(built.json)? == json.decode(json.encode(wanted)?)?, built.json
      compared += 1
    }
  }

  assert compared == 5
}

test every_invalid_fixture_event_is_refused_with_its_code { |ctx|
  let config = configured(test.temp_dir(ctx)?)?
  let manifest = json.read(fixtures()? / "manifest.json")?.require(Manifest)?
  var not_built: List[Str] = []
  for entry in manifest.cases {
    let name = entry.get("name")?.require(Str)?
    let changes = (entry.get("events") ?? []).require(List[Map[Any]])?
    let expressible = changes.len() == 1 and [key for key in changes[0].keys() if key not in EXPRESSED] == []
    var event = manifest.base
    if expressible { for {key, value} in changes[0] { event[key] = value } }
    let failure = (event.get("error") ?? {code: ""}).require(Map[Any]) ?? {}
    let made = if expressible and failure.keys() == ["code"] { from_wire(event) } else { null }
    if made == null {
      not_built += [name]
      continue
    }

    let code = code_of(stats_producer.build(config, made, manifest.nowMs))
    assert code == entry.get("code")?.require(Str)?, f"{name}: {code}"
  }

  assert (not_built |> sort) == (NOT_BUILT |> sort), not_built.join(", ")
  assert manifest.cases.len() - not_built.len() == 20, f"{manifest.cases.len() - not_built.len()} cases were built"
}

test a_final_newline_is_not_part_of_a_valid_label { |ctx|
  let config = configured(test.temp_dir(ctx)?)?
  assert code_of(stats_producer.build(config, operation({name: "job.run\n"})?, NOW)) == "invalid_operation"
  assert code_of(stats_producer.build(config, operation({id: "e1\n"})?, NOW)) == "invalid_event_id"
}

test a_clock_that_goes_backwards_never_changes_an_event { |ctx|
  let config = configured(test.temp_dir(ctx)?)?
  let finished = operation()?
  let first = stats_producer.build(config, finished, NOW)?
  assert stats_producer.build(config, finished, NOW - 200000)? == first
  assert code_of(stats_producer.build(config, finished, NOW - 400000)) == "future_event"
  assert code_of(stats_producer.build(config, finished, NOW + 604800000)) == "expired_event"
  assert code_of(stats_producer.build(config, operation({duration_ms: -30})?, NOW)) == "invalid_duration"
}

test an_event_id_is_stable_and_belongs_to_one_host { |ctx|
  let config = configured(test.temp_dir(ctx)?)?
  let id = stats_producer.event_id(config, "job-1")
  assert id == hash.sha256(bytes.from_text(f"{HOST}\njob-1")).hex() and id.byte_len() == 64
  assert id == stats_producer.event_id(config, "job-1")
  assert id != stats_producer.event_id(config, "job-2")
  assert id != stats_producer.event_id({...config, host: "h_ffffffffffffffffffffffffffffffff"}, "job-1")
}

test batches_keep_the_order_the_bytes_and_both_limits { |ctx|
  let config = configured(test.temp_dir(ctx)?)?
  assert stats_producer.batches([])? == []
  var work: Map[Int] = {}
  for index in range(16) { work[f"key{index}aaaaaaaaaaaaaaaaaaaaaaaaa"] = 1000000000000 }
  let small = [stats_producer.build(config, operation({id: f"e{index}"})?, NOW)? for index in range(129)]
  let large = [stats_producer.build(config, operation({id: f"e{index}", work: work})?, NOW)? for index in range(129)]
  assert [batch.ids.len() for batch in stats_producer.batches(small)?] == [128, 1]
  for events in [small, large] {
    let made = stats_producer.batches(events)?
    assert [id for batch in made for id in batch.ids] == [event.id for event in events]
    for index in range(made.len()) {
      let batch = made[index]
      let body = json.decode(batch.body)?.require(Body)?
      assert json.encode(body.producer)? == json.encode(stats_producer.PACKAGE)?
      assert [event.get("eventId")?.require(Str)? for event in body.events] == batch.ids
      assert batch.body.byte_len() <= 65536
      if events == large and index + 1 < made.len() { assert batch.body.byte_len() + large[0].json.byte_len() > 65536 }
    }
  }
}

pure filler(length: Int) -> Str { ["x" for _ in range(length)].join("") }

test a_batch_is_filled_to_the_last_byte {
  let empty = only([event("a", "")])?.body.byte_len()
  let most = filler(65536 - empty - 11)
  let full = [event("a", most), event("b", "0123456789")]
  assert [batch.body.byte_len() for batch in stats_producer.batches(full)?] == [65536]
  let over = [event("a", most + "x"), event("b", "0123456789")]
  assert stats_producer.batches(over)?.len() == 2
  assert stats_producer.batches([event("a", filler(65537 - empty))]) is Err(stats_producer.EventError.Refused {code: "too_large", ..})
  assert stats_producer.batches([full[1], full[1]]) is Err(stats_producer.EventError.Refused {code: "duplicate_event_id", ..})
}

test the_package_identity_fits_the_contract {
  assert stats_producer.PACKAGE.name == "stats-xsh"
  assert rx"^[0-9][A-Za-z0-9._+-]{0,63}$".matches(stats_producer.PACKAGE.version)
}

pure reply(status: Int, text: Str) -> NetResponse {
  {
    status: status,
    body: bytes.from_text(text),
    reason: "",
    bytes: text.byte_len(),
    headers: [],
    url: "",
    effective_url: "",
    redirect_count: 0,
    truncated: false,
  }
}

pure refusal(code: Str) -> Str { "{\"error\":{\"code\":\"" + code + "\",\"message\":\"why\"}}" }

type Row = {status: Int, text: Str, one: stats_producer.Answer, two: stats_producer.Answer}

pure row(status: Int, text: Str, one: stats_producer.Answer, two: stats_producer.Answer) -> Row {
  {status: status, text: text, one: one, two: two}
}

pure both(status: Int, text: Str, answer: stats_producer.Answer) -> Row { row(status, text, answer, answer) }

test every_answer_has_one_meaning { |ctx|
  let config = configured(test.temp_dir(ctx)?)?
  let one = only([event("a", "1")])?
  let two = only([event("a", "1"), event("b", "2")])?
  let rows = [
    row(
      202,
      "{\"accepted\":1,\"duplicate\":0}",
      stats_producer.Acknowledged({accepted: 1, duplicate: 0}),
      stats_producer.Uncertain("malformed_answer"),
    ),
    row(
      200,
      "{\"accepted\":0,\"duplicate\":2}",
      stats_producer.Uncertain("malformed_answer"),
      stats_producer.Acknowledged({accepted: 0, duplicate: 2}),
    ),
    both(200, "<html>sign in</html>", stats_producer.Uncertain("malformed_answer")),
    both(200, "{\"accepted\":-1,\"duplicate\":2}", stats_producer.Uncertain("malformed_answer")),
    row(
      409,
      refusal("event_conflict"),
      stats_producer.Conflict({code: "event_conflict", id: "a"}),
      stats_producer.Conflict({code: "event_conflict", id: null}),
    ),
    row(
      400,
      refusal("expired_event"),
      stats_producer.Refused({code: "expired_event", id: "a"}),
      stats_producer.Refused({code: "expired_event", id: null}),
    ),
    row(
      413,
      refusal("too_large"),
      stats_producer.Refused({code: "too_large", id: "a"}),
      stats_producer.Refused({code: "too_large", id: null}),
    ),
    both(429, refusal("rate_limited"), stats_producer.RateLimited),
    both(401, refusal("unauthorized"), stats_producer.Misconfigured("unauthorized")),
    both(404, refusal("not_found"), stats_producer.Misconfigured("not_found")),
    both(400, "Bad Request", stats_producer.Misconfigured("http_400")),
    both(400, refusal(TOKEN), stats_producer.Misconfigured("http_400")),
    both(302, "", stats_producer.Misconfigured("http_302")),
    both(408, "", stats_producer.Uncertain("http_408")),
    both(503, refusal("unavailable"), stats_producer.Uncertain("http_503")),
  ]
  for row in rows {
    test.mock(ctx, "net.request", {method: "POST"}, Ok(reply(row.status, row.text)), times: 2)?
    assert stats_producer.send(config, one) == row.one, f"{row.status} for one event"
    assert stats_producer.send(config, two) == row.two, f"{row.status} for two events"
  }
}

test a_code_that_repeats_the_token_is_not_passed_on { |ctx|
  let dir = test.temp_dir(ctx)?
  let config = stats_producer.load(settings(dir, {token: "lowercase"})?)?.require(stats_producer.Config)?
  let batch = only([event("a", "1")])?
  test.mock(ctx, "net.request", {method: "POST"}, Ok(reply(400, refusal("bad_lowercase"))))?
  assert stats_producer.send(config, batch) == stats_producer.Misconfigured("http_400")
}

test a_resend_carries_the_same_bytes { |ctx|
  let config = configured(test.temp_dir(ctx)?)?
  let event = stats_producer.build(config, operation()?, NOW)?
  let stored = json.encode(event)?
  test.mock(ctx, "net.request", {method: "POST"}, Ok(reply(503, "")), times: 2)?
  assert stats_producer.send(config, only([event])?, deadline: 2s) == stats_producer.Uncertain("http_503")
  let read_back = json.decode(stored)?.require(stats_producer.Event)?
  let _ = stats_producer.send(config, only([read_back])?, deadline: 2s)
  let calls = test.calls(ctx, "net.request")
  assert calls.len() == 2 and calls[0].args == calls[1].args
  assert calls[0].args.url == "https://stats.test/ingest/observe/v1/tansu/batches"
  assert calls[0].args.timeout == 2s and calls[0].args.redirects == 0
}

test without_a_file_there_is_no_configuration_and_nothing_happens { |ctx|
  let dir = test.temp_dir(ctx)?
  assert stats_producer.load(dir / "stats.json")? == null
  assert stats_producer.load(dir / "absent/stats.json")? == null
  assert fs.children(dir)?.collect() == []
}

test a_configuration_or_token_file_open_to_others_is_refused { |ctx|
  let dir = test.temp_dir(ctx)?
  let secret = dir / "token"
  secret.write(f"{TOKEN}\n")?
  for mode in [0o640, 0o604, 0o620, 0o602, 0o601] {
    let file = settings(dir)?
    file.chmod(mode)?
    assert "mode 0600" in message(stats_producer.load(file)), f"configuration mode {mode}"
    secret.chmod(mode)?
    assert "mode 0600" in message(stats_producer.load(settings(dir, {token: "", token_file: secret.display()})?)), f"token mode {mode}"
  }

  secret.chmod(0o400)?
  let config = stats_producer.load(settings(dir, {token: "", token_file: secret.display()})?)?.require(stats_producer.Config)?
  assert config.token_file == secret
  let batch = only([event("a", "1")])?
  test.mock(ctx, "net.request", {method: "POST"}, Ok(reply(503, "")), times: 2)?
  let _ = stats_producer.send(config, batch)
  secret.chmod(0o600)?
  secret.write("rotated")?
  let _ = stats_producer.send(config, batch)
  let headers = [call.args.headers.require(List[NetHeader])?[0].value for call in test.calls(ctx, "net.request")]
  assert headers == [f"Bearer {TOKEN}", "Bearer rotated"]
  secret.chmod(0o644)?
  assert stats_producer.send(config, batch) == stats_producer.Misconfigured("token_unavailable")
  assert test.calls(ctx, "net.request").len() == 2
}

test a_linked_configuration_is_refused { |ctx|
  let dir = test.temp_dir(ctx)?
  fs.symlink(settings(dir)?, dir / "link.json")?
  assert stats_producer.load(dir / "link.json") is Err(_)
  fs.symlink(dir / "absent", dir / "dangling.json")?
  assert stats_producer.load(dir / "dangling.json") is Err(_)
}

test a_configuration_that_cannot_work_is_refused_without_being_quoted { |ctx|
  let dir = test.temp_dir(ctx)?
  let bad: List[Map[Str]] = [
    {endpoint: "http://stats.test"},
    {endpoint: "https://stats.test/path"},
    {endpoint: "https://user@stats.test"},
    {endpoint: "http://127.0.0.1.evil.test"},
    {endpoint: ""},
    {service: "Tansu"},
    {service: ""},
    {host: "lisa"},
    {host: ""},
    {token: "two words"},
    {token: ""},
    {token_file: "/nowhere"},
    {token: "", token_file: "relative"},
    {tokne: "x"},
  ]
  for changes in bad {
    let said = message(stats_producer.load(settings(dir, changes)?))
    assert said.starts_with("the Stats configuration") or said.starts_with("token_file"), f"{json.encode(changes)?}: {said}"
    assert TOKEN not in said
  }

  for good in ["https://stats.test:8443", "http://127.0.0.1:4100", "http://[::1]:4100", "http://box.tail1.ts.net"] {
    assert stats_producer.load(settings(dir, {endpoint: good})?)?.require(stats_producer.Config)?.endpoint == good
  }

  let file = dir / "stats.json"
  for text in [f"\"{TOKEN}\"", "{\"token\":\"" + TOKEN + "\"", TOKEN, "[]", ""] {
    file.write(text)?
    let said = message(stats_producer.load(file))
    assert said.starts_with("the Stats configuration") and TOKEN not in said, said
  }
}

test nothing_a_program_prints_holds_the_token { |ctx|
  let dir = test.temp_dir(ctx)?
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  listener.close()
  let file = settings(dir, {endpoint: f"http://127.0.0.1:{port}"})?
  (dir / "stats_producer.xsh").write((package()? / "stats_producer.xsh").read_text()?)?
  let source = """
use stats_producer
let config = stats_producer.load(Path(args[0]))?.require(stats_producer.Config)?
print f"{config.endpoint} {config.service} {config.host} {config.token_file} {config.token_in_config}"
let made = stats_producer.batches([stats_producer.Event(id: "a", json: "1")])?
let batch = made[0]
print (json.encode(batch)?)
match stats_producer.send(config, batch) {
  stats_producer.Uncertain(why) => print $why
  else => print "unexpected"
}
Path(args[0]).chmod(0o644)?
match stats_producer.send(config, batch) {
  stats_producer.Misconfigured(why) => print $why
  else => print "unexpected"
}
let _ = stats_producer.load(Path(args[0]))?
"""
  let ran = test.run_xsh(ctx, source, script_args: [file.display()], env: {XSH_MODULE_PATH: dir.display()})?
  assert ran.status == 3, ran.stderr
  assert "connect\ntoken_unavailable\n" in ran.stdout and "mode 0600" in ran.stderr, ran.stdout + ran.stderr
  assert TOKEN not in ran.stdout and TOKEN not in ran.stderr
}
