##! Reads of a database written by an earlier release, recorded from that release.
use routes
use schema
use transport

type Read = {atMs: Int, path: Str, status: Int, headers: Map[Str], body: Str}
type Recorded = {reads: List[Read]}
type VersionRow = {version: Int}

const RELEASE = p"fixtures/release-4ec18abadc83"

proc first_clock() -> Int { 1793510415000 }
proc second_clock() -> Int { 1793510460100 }
proc third_clock() -> Int { 1793510460101 }
proc last_clock() -> Int { 1793514015000 }

proc read(db: SqliteDb, recorded: Read) -> Result[transport.Response, Error] {
  let request = transport.Request(method: "GET", target: f"/api/v1{recorded.path}", authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
  match recorded.atMs {
    1793510415000 => routes.handle(request, db, "tailnet", first_clock)
    1793510460100 => routes.handle(request, db, "tailnet", second_clock)
    1793510460101 => routes.handle(request, db, "tailnet", third_clock)
    1793514015000 => routes.handle(request, db, "tailnet", last_clock)
    else => { fail f"no clock for {recorded.atMs}" }
  }
}

pure same_body(body: Bytes, recorded: Str) -> Result[Bool, Error] {
  if recorded.starts_with("{") { return Ok(json.decode(body.utf8()?)? == json.decode(recorded)?) }
  Ok(f"{body.len()} bytes, sha256 {hash.sha256(body).hex()}" == recorded)
}

test a_database_from_an_earlier_release_reads_the_same_after_the_upgrade {
  let recorded = json.read(RELEASE / "reads.json")?.require(Recorded)?
  assert recorded.reads.len() > 180
  with db = sqlite.memory()? {
    for statement in (RELEASE / "installation.sql").read_text()?.lines() {
      continue when statement == ""
      let _ = db.execute(statement)?
    }
    assert sqlite.rows(db, "SELECT version FROM schema_version")?.require(List[VersionRow])?[0].version == 13
    schema.initialize(db)?
    assert sqlite.rows(db, "SELECT version FROM schema_version")?.require(List[VersionRow])?[0].version == 16
    for expected in recorded.reads {
      let name = f"{expected.path} at {expected.atMs}"
      let response = read(db, expected)?
      assert response.status == expected.status, name
      assert response.media == expected.headers.get("content-type")?, name
      assert (response.etag ?? "") == (expected.headers.get("etag") ?? ""), name
      assert same_body(response.body, expected.body)?, f"{name}: {response.body.decode_lossy()}"
    }
  }
}
