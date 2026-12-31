use gateway
use transport

pure request(supplied: Str?, identity: Str?, authorization: Str?) -> transport.Request {
  transport.Request(method: "GET", target: "/", authorization: authorization, content_type: null, encoding: null, gateway_secret: supplied, tailnet_identity: identity, body: b"")
}

test gateway_requires_its_own_secret_and_identity {
  assert gateway.authorized(request("shared", "user:person@example.com", null), "shared")
  assert gateway.authorized(request("shared", "tags:tag:server,tag:build-1", null), "shared")
  assert !gateway.authorized(request(null, "user:person", "Bearer shared"), "shared")
  assert !gateway.authorized(request("wrong", "user:person", null), "shared")
  assert !gateway.authorized(request("", "user:person", null), "")
  assert !gateway.authorized(request("shared", null, null), "shared")
}

test gateway_rejects_invalid_identities {
  for identity in ["user:", "user:a b", "user:a,b", "tags:tag:A", "tags:tag:a,", "user:a\tb", "tags:tag:"] {
    assert !gateway.authorized(request("shared", identity, null), "shared")
  }
  assert !gateway.authorized(request("shared", "user:" + "a".repeat(512)?, null), "shared")
  assert gateway.authorized(request("shared", "user:" + "a".repeat(507)?, null), "shared")
}
