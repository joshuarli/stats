use config
use dispatch
use http
use schema
use worker_state

const NOW = 1793510460000

proc status_for(secret: Str, supplied: Str?, identity: Str?, authorization: Str?) -> Result[Int, Error] {
  var headers: Map[Str] = {}
  if let value = supplied { headers["stats-gateway-secret"] = value }
  if let value = identity { headers["stats-tailnet-identity"] = value }
  if let value = authorization { headers["authorization"] = value }
  let request = http.Request(method: "GET", target: "/api/v1/hosts", path: "/api/v1/hosts", query: null, origin: "http://localhost", headers:, body: b"", too_large: false)
  with db = sqlite.memory()? {
    schema.initialize(db)?
    with metrics = sqlite.memory()? {
      let context = dispatch.Context(
        db:, metrics_db: metrics,
        subject: worker_state.Subject(state_path: p".work/tmp/gateway-state", database: p".work/tmp/gateway-db", metrics_database: p".work/tmp/gateway-metrics", observe_dir: p".work/tmp/gateway-observe", identity: null, start_time_ms: 0),
        assets_dir: p".", auth: config.Auth(kind: .Gateway, secret:), loopback: true, transport: "tcp", now_ms: NOW, release: null,
      )
      let response = dispatch.handle(request, context)?
      response.status
    }?
  }
}

test gateway_requires_its_own_secret_and_identity {
  assert status_for("shared", "shared", "user:person@example.com", null)? == 200
  assert status_for("shared", "shared", "tags:tag:server,tag:build-1", null)? == 200
  assert status_for("shared", null, "user:person", "Bearer shared")? == 401
  assert status_for("shared", "wrong", "user:person", null)? == 401
  assert status_for("", "", "user:person", null)? == 503
  assert status_for("shared", "shared", null, null)? == 401
}

test gateway_rejects_invalid_identities {
  for identity in ["user:", "user:a b", "user:a,b", "tags:tag:A", "tags:tag:a,", "user:a\tb", "tags:tag:"] {
    assert status_for("shared", "shared", identity, null)? == 401
  }
  assert status_for("shared", "shared", "user:" + "a".repeat(512)?, null)? == 401
  assert status_for("shared", "shared", "user:" + "a".repeat(507)?, null)? == 200
}
