##! Parse query parameters the way URLSearchParams exposes them.
## One decoded query parameter in request order.
export type QueryParam = {key: Str, value: Str}

## Decode all pairs after the first `?`, keeping malformed escapes literal.
export pure params(target: Str) -> List[QueryParam] {
  let pieces = target.split("?")
  guard pieces.len() > 1 else { return [] }
  let result: List[QueryParam] = collect {
    for item in pieces[1..].join("?").split("&") {
      continue when item == ""
      let pair = item.split("=")
      let raw_key = pair[0]
      let raw_value = pair[1..].join("=")
      let key = raw_key.percent_decode(plus_as_space: true) ?? raw_key
      let value = raw_value.percent_decode(plus_as_space: true) ?? raw_value
      yield QueryParam(key:, value:)
    }
  }
  result
}

## First value for a key, or null when absent.
export pure first(items: List[QueryParam], key: Str) -> Str? {
  for item in items {
    if item.key == key { return item.value }
  }
  null
}

## Distinct key names in first-seen order.
export pure keys(items: List[QueryParam]) -> List[Str] {
  var result: List[Str] = []
  for item in items {
    if !(item.key in result) { result += [item.key] }
  }
  result
}

## Every value for a key in order.
export pure all(items: List[QueryParam], key: Str) -> List[Str] {
  [item.value for item in items if item.key == key]
}

pure hex_value(text: Str, base: Int, limit: Int) -> Int? {
  let digits = "0123456789abcdef"
  var value = 0
  for index in range(text.byte_len()) {
    let char = text[index..index + 1].lower()
    guard let at = digits.find(char) else { return null }
    guard at < base else { return null }
    guard value <= (limit - at) / base else { return null }
    value = value * base + at
  }
  value
}

## Number() conversion restricted to values that pass Number.isSafeInteger.
export pure number_value(text: Str) -> Int? {
  let trimmed = text.trim()
  return 0 when trimmed == ""
  if rx"\A0[xX][0-9a-fA-F]+\z".matches(trimmed) { return hex_value(trimmed[2..], 16, 9007199254740991) }
  if rx"\A0[bB][01]+\z".matches(trimmed) { return hex_value(trimmed[2..], 2, 9007199254740991) }
  if rx"\A0[oO][0-7]+\z".matches(trimmed) { return hex_value(trimmed[2..], 8, 9007199254740991) }
  guard rx"\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z".matches(trimmed) else { return null }
  let number = trimmed as Float
  guard number >= -9007199254740991.0 and number <= 9007199254740991.0 else { return null }
  guard let whole = number.floor() else { return null }
  guard whole.float() == number else { return null }
  whole
}
