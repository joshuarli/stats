use observe_model
use observe_schema
use observe_routes

type GoldenStep = {label: Str, method: Str, target: Str, contentType: Str?, requestBody: Str?, status: Int, responseBody: Any, serverTiming: Str?}
type Golden = {T0: Int, service: Str, steps: List[GoldenStep]}

proc zero_monotonic() -> Int { 0 }

proc query_of(target: Str) -> Result[List[observe_routes.QueryParam], Error] {
  let parts = target.split("?")
  if parts.len() < 2 { return Ok([]) }
  var params: List[observe_routes.QueryParam] = []
  for item in parts[1].split("&") {
    if item == "" { continue }
    let kv = item.split("=")
    let key = kv[0].percent_decode(plus_as_space: true) ?? kv[0]
    let value = if kv.len() > 1 { kv[1..].join("=").percent_decode(plus_as_space: true) ?? kv[1..].join("=") } else { "" }
    params += [observe_routes.QueryParam(key:, value:)]
  }
  Ok(params)
}

proc path_of(target: Str) -> Str {
  target.split("?")[0]
}

proc normalized(text: Str) -> Result[Str, Error] {
  if text == "" { return Ok("") }
  Ok(json.encode(json.decode(text)?)?)
}

## Goldens in fixtures/route-golden.json were recorded once from the reference
## TypeScript handleApi implementation with this exact request sequence and T0 clock.
test reference_route_goldens_match {
  let golden = json.decode(p"packages/xsh-observe/fixtures/route-golden.json".read_text()?)?.require(Golden)?
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let registration = observe_routes.ServiceRegistration(name: golden.service, expectedProducers: null, finite: false)
    let clock = observe_routes.RouteClock(nowMs: golden.T0, monotonic: zero_monotonic)
    for step in golden.steps {
      let request = observe_routes.ParsedRequest(method: step.method, path: path_of(step.target), query: query_of(step.target)?, content_type: step.contentType, content_length: null, body: step.requestBody ?? "")
      let response = observe_routes.handle(request, db, registration, clock)?
      assert response.status == step.status, f"{step.label}: status {response.status} != {step.status} {response.body ?? ""}"
      if step.responseBody == null {
        assert response.body == null or response.body == "", f"{step.label}: expected empty body"
      } else {
        let actual = normalized(response.body ?? "")?
        let expected = normalized(json.encode(step.responseBody)?)?
        assert actual == expected, f"{step.label}: body mismatch\nactual: {actual}\nexpected: {expected}"
      }
      if let timing = step.serverTiming {
        let header = response.headers.get("Server-Timing") ?? ""
        let normalized_timing = rx"dur=[0-9.]+".replace(header, with: "dur=X")
        assert normalized_timing == timing, f"{step.label}: timing {normalized_timing} != {timing}"
      }
    }
  }
}
