use observe_http

test observe_dispatch_service_and_path_rules {
  assert observe_http.api_service("/api/observe/tansu/external") == "tansu"
  assert observe_http.api_service("/api/observe/usr-memories/issues") == "usr-memories"
  assert observe_http.api_service("/api/observe/Bad/external") == null
  assert observe_http.api_service("/api/observe/") == null
  assert observe_http.ingest_service("/ingest/observe/v1/tansu/batches") == "tansu"
  assert observe_http.ingest_service("/ingest/observe/v1/tansu/nope") == null
  assert observe_http.state_write_cap("POST", "/api/observe/tansu/issues/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef/state") == 256
  assert observe_http.state_write_cap("GET", "/api/observe/tansu/issues/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef/state") == null
  assert observe_http.state_write_cap("POST", "/api/observe/tansu/issues/bad/state") == null
  assert observe_http.is_json_content_type("application/json; charset=utf-8")
  assert !observe_http.is_json_content_type("text/plain")
  assert observe_http.starts_json("application/jsonx")
}
