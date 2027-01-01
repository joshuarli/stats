##! Decode and render the native runtime series produced by the Node receiver.
use display

## A native-series response is invalid or outside the supported producer subset.
export error NativeSeriesError = InvalidSeries | InvalidSample | Unsupported

type Point = {atMs: Int, identity: Any, value: Any}
type Series = {family: Str, fromMs: Int, toMs: Int, points: List[Point]}

pure integer(value: Any) -> Result[Int, Error] {
  if let Ok(number) = value.require(Int) {
    fail "integer outside JavaScript safe range" if number < -9007199254740991 or number > 9007199254740991
    return Ok(number)
  }
  let number = value.require(Float)?
  fail "integer outside JavaScript safe range" if number < -9007199254740991.0 or number > 9007199254740991.0
  let result = number.floor()?
  fail "expected integer" if number != result.float()
  Ok(result)
}

pure numeric(value: Any) -> Result[Float, Error] {
  if let Ok(integer_value) = value.require(Int) {
    fail "unsupported native series number" if integer_value < -9007199254740991 or integer_value > 9007199254740991
    return Ok(integer_value.float())
  }
  value.require()
}

pure normalize_number(value: Any) -> Result[Any, Error] {
  if let Ok(integer_value) = value.require(Int) { let _ = numeric(value)?; return Ok(integer_value) }
  let number = numeric(value)?
  if number >= -9007199254740991.0 and number <= 9007199254740991.0 {
    let integer_value = number.floor()?
    return Ok(integer_value) when integer_value.float() == number
  }
  Ok(number)
}

pure safe_json(value: Any) -> Result[Unit, Error] {
  return Ok(()) when value == null or value is Str or value is Bool
  if value is Int or value is Float { let _ = numeric(value)?; return Ok(()) }
  if let Ok(items) = value.require(List[Any]) {
    for item in items { safe_json(item) }
    return Ok(())
  }
  let fields = value.require(Map[Any])?
  for {key: _, value: item} in fields { safe_json(item) }
  Ok(())
}

# JS uses fixed notation in [1e-6, 1e21) and scientific notation outside it.
pure number_text(value: Float) -> Result[Str, Error] {
  return Ok("0") when value == 0.0
  let sign = if value < 0.0 { "-" } else { "" }
  let magnitude = value.abs()
  let digits = f"{magnitude}"
  return Ok(sign + digits) when magnitude >= 0.000001 and magnitude < 1e21
  if magnitude < 0.000001 {
    var start = 2
    while start < digits.byte_len() and digits[start..start + 1] == "0" { start += 1 }
    fail "unsupported number" if start >= digits.byte_len()
    let exponent = start - 1
    let tail = digits[start + 1..]
    let fraction = if tail.is_empty() { "" } else { "." + tail }
    return Ok(f"{sign}{digits[start..start + 1]}{fraction}e-{exponent}")
  }
  var end = digits.byte_len()
  while end > 1 and digits[end - 1..end] == "0" { end -= 1 }
  let exponent = digits.byte_len() - 1
  let fraction = if end == 1 { "" } else { "." + digits[1..end] }
  Ok(f"{sign}{digits[0..1]}{fraction}e+{exponent}")
}

pure normalize_value(value: Any) -> Result[Any, Error] {
  return Ok(null) when value == null
  return normalize_number(value) when value is Int or value is Float
  let fields = value.require(Map[Any])?
  var result: Map[Any] = {}
  for {key, value: item} in fields {
    result[key] = if item == null { null } else { normalize_number(item)? }
  }
  Ok(result)
}

pure valid_identity(value: Any) -> Result[Unit, Error] {
  return Ok(()) when value == null
  let fields = value.require(Map[Any])?
  safe_json(value)
  for name in ["release", "sourceCommit", "node"] {
    if name in fields { let _ = fields.get(name)?.require(Str?)? }
  }
  if "processStartMs" in fields and fields.get("processStartMs")? != null { let _ = integer(fields.get("processStartMs")?)? }
  Ok(())
}

pure decode(body: Str) -> Result[Series, Error] {
  let input = json.decode(body)?
  if input == null or input is Str or input is Int or input is Float or input is Bool {
    return Err(NativeSeriesError.InvalidSeries("expected a native series object"))
  }
  guard let root = input.require(Map[Any]) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let family = (root.get("family") ?? null).require(Str) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let from = integer(root.get("fromMs") ?? null) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let to = integer(root.get("toMs") ?? null) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let identities = (root.get("identities") ?? null).require(List[Any]) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  guard let values = (root.get("points") ?? null).require(List[Any]) else { return Err(NativeSeriesError.InvalidSeries("invalid native series")) }
  fail "unsupported native series size" if values.len() > 8640
  let points: List[Point] = collect {
    for value in values {
      guard let row = value.require(Map[Any]) else { return Err(NativeSeriesError.InvalidSample("invalid native sample")) }
      guard let at = integer(row.get("atMs") ?? null) else { return Err(NativeSeriesError.InvalidSample("invalid native sample")) }
      guard let index = integer(row.get("identity") ?? null) else { return Err(NativeSeriesError.InvalidSample("invalid native sample")) }
      if index < 0 or index >= identities.len() or "value" not in row { return Err(NativeSeriesError.InvalidSample("invalid native sample")) }
      let identity = identities[index]
      if valid_identity(identity) is Err(_) { return Err(NativeSeriesError.Unsupported("unsupported native series value")) }
      guard let metric = normalize_value(row.get("value")?) else { return Err(NativeSeriesError.Unsupported("unsupported native series value")) }
      yield Point(atMs: at, identity:, value: metric)
    }
  }
  Ok(Series(family:, fromMs: from, toMs: to, points:))
}

pure display_number(value: Any) -> Result[Str, Error] { number_text(numeric(value)?) }

pure display_metric(body: Str, value: Any, index: Int) -> Result[Str, Error] {
  return Ok("-") when value == null
  return display_number(value) when value is Int or value is Float
  let fields = value.require(Map[Any])?
  let names = json.declared_keys(body, path: ["points", index, "value"])?
  var seen = []
  let entries: List[Str] = collect {
    for name in names {
      fail "unsupported duplicate metric key" if name in seen
      seen += [name]
      let item = fields.get(name)?
      let text = if item == null { "null" } else { display_number(item)? }
      yield json.encode(name)? + ":" + text
    }
  }
  Ok("{" + entries.join(",") + "}")
}

proc timestamp(value: Int) -> Result[Str, Error] {
  fail "unsupported native series timestamp" if value < 0 or value > 8640000000000000
  let text = display.timestamp(value)?
  if text.starts_with("+") and text.split("-")[0].byte_len() == 6 { return Ok("+0" + text[1..]) }
  Ok(text)
}

pure identity_text(value: Any, name: Str) -> Result[Str, Error] {
  return Ok("-") when value == null
  let fields = value.require(Map[Any])?
  let item = fields.get(name) ?? null
  if item == null { Ok("-") } else { item.require() }
}

proc started(value: Any) -> Result[Str, Error] {
  return Ok("-") when value == null
  let fields = value.require(Map[Any])?
  let item = fields.get("processStartMs") ?? null
  return Ok("-") when item == null
  timestamp(integer(item)?)
}

## Decode a raw native series and print the reference text unless machine output is requested.
export proc render(body: Str, machine: Bool) -> Result[Map[Any], Error] {
  let series = decode(body)?
  let from = timestamp(series.fromMs)?
  let to = timestamp(series.toMs)?
  # The Node command renders even for JSON, so validate all displayed timestamps first.
  let start = if series.points.len() > 50 { series.points.len() - 50 } else { 0 }
  var rows = [["time", "value", "release", "source", "node", "started"]]
  for i in range(series.points.len()) {
    guard i >= start else { continue }
    let point = series.points[i]
    rows += [[timestamp(point.atMs)?, display_metric(body, point.value, i)?, identity_text(point.identity, "release")?, identity_text(point.identity, "sourceCommit")?, identity_text(point.identity, "node")?, started(point.identity)?]]
  }
  if !machine {
    if series.points.is_empty() { print f"no native {series.family} samples from {from} to {to}" } else {
      let count = series.points.len()
      print f"native {series.family} from {from} to {to}, {count} sample(s), newest last"
      display.table(rows)
    }
  }
  Ok({family: series.family, fromMs: series.fromMs, toMs: series.toMs, points: series.points})
}
