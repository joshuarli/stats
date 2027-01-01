##! Arithmetic on canonical unsigned telemetry counters.

## Check the canonical unsigned decimal counters used by the Node receiver.
export pure valid_decimal(value: Str) -> Bool {
  rx"\A(0|[1-9][0-9]{0,19})\z".matches(value) and (value.byte_len() < 20 or value <= "18446744073709551615")
}

## Sum decimal increments without limiting a rollup to one unsigned counter.
export pure add(a: Str, b: Str) -> Result[Str, Error] {
  var result = ""
  var carry = 0
  let size = if a.byte_len() > b.byte_len() { a.byte_len() } else { b.byte_len() }
  for i in range(size) {
    var value = carry
    if i < a.byte_len() { value += a[a.byte_len() - i - 1..a.byte_len() - i] as Int }
    if i < b.byte_len() { value += b[b.byte_len() - i - 1..b.byte_len() - i] as Int }
    result = f"{value % 10}{result}"
    carry = value / 10
  }
  if carry > 0 { result = f"{carry}{result}" }
  Ok(result)
}

## Return the exact increment, or null for a counter reset.
export pure decimal_difference(current: Str, previous: Str) -> Result[Str?, Error] {
  guard current.byte_len() >= previous.byte_len() else { return null }
  if current.byte_len() == previous.byte_len() {
    for i in range(current.byte_len()) {
      let a = current[i..i + 1] as Int
      let b = previous[i..i + 1] as Int
      return null when a < b
      break when a > b
    }
  }
  var result = ""
  var borrow = 0
  for i in range(current.byte_len()) {
    let at = current.byte_len() - i - 1
    let digit = current[at..at + 1] as Int
    var prior = 0
    if i < previous.byte_len() {
      let pos = previous.byte_len() - i - 1
      prior = previous[pos..pos + 1] as Int
    }
    var value = digit - prior - borrow
    borrow = 0
    if value < 0 {
      value += 10
      borrow = 1
    }
    result = f"{value}{result}"
  }
  var first = 0
  for i in range(result.byte_len() - 1) {
    guard result[i..i + 1] == "0" else { break }
    first += 1
  }
  result[first..]
}
