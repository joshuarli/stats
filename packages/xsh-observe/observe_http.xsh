##! Observe path, body-cap and media rules shared with the HTTP server.

## Maximum body bytes accepted for an issue state mutation.
export const MAX_OBSERVE_BODY_BYTES = 256
## Service-relative route for an observe ingest batch.
export const INGEST_BATCH_PATH = "/ingest/observe/v1/batches"
const API_SERVICE = rx"^/api/observe/([a-z][a-z0-9-]{0,31})(?:/|$)"
const API_ROUTE = rx"^/api/observe/[a-z][a-z0-9-]{0,31}(/.*)$"
const INGEST_SERVICE = rx"^/ingest/observe/v1/([a-z][a-z0-9-]{0,31})/batches$"
const STATE_PATH = rx"^/api/observe/[a-z][a-z0-9-]{0,31}/issues/[0-9a-f]{64}/state$"

## Service slug in an observe API path, when present.
export pure api_service(path: Str) -> Str? {
  let parts = API_SERVICE.captures(path)
  if parts.is_empty() { return null }
  parts[1]
}

## Service-relative observe API path, when the caller has matched a service slug.
export pure api_route_path(path: Str) -> Str? {
  let parts = API_ROUTE.captures(path)
  if parts.is_empty() { return null }
  parts[1]
}

## Service slug in an observe ingest batch path, when present.
export pure ingest_service(path: Str) -> Str? {
  let parts = INGEST_SERVICE.captures(path)
  if parts.is_empty() { return null }
  parts[1]
}

## Body cap for an observe write route, or null when the route rejects the method.
export pure state_write_cap(method: Str, path: Str) -> Int? {
  if method == "POST" and STATE_PATH.matches(path) { return MAX_OBSERVE_BODY_BYTES }
  null
}

## True when a content-type names JSON before any parameters.
export pure is_json_content_type(content_type: Str?) -> Bool {
  guard let value = content_type else { return false }
  value.split(";")[0].trim().lower() == "application/json"
}

## Parses a JSON content type check used by the ingest and state routes.
export pure starts_json(content_type: Str?) -> Bool {
  guard let value = content_type else { return false }
  value.lower().starts_with("application/json")
}
