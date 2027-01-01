##! Decode persisted rollups with Node's binary64 gauge sums.

type Decoded = {value: Any, text: Str}

pure gauge_path(path: List[Str]) -> Bool {
  return path[0] == "" and path[1] == "gauges" when path.len() == 3
  if path.len() == 4 {
    return path[0] == "" and (path[1] == "psi" or (path[1] == "filesystems" and path[3] in ["total", "available"]) or (path[1] == "services" and path[3] == "memoryCurrent"))
  }
  false
}

pure wide_integer(number: Str) -> Bool {
  return false unless rx"\A-?(0|[1-9][0-9]*)\z".matches(number)
  let negative = number.starts_with("-")
  let magnitude = if negative { number[1..] } else { number }
  let limit = if negative { "9223372036854775808" } else { "9223372036854775807" }
  magnitude.byte_len() > 19 or (magnitude.byte_len() == 19 and magnitude > limit)
}

# The normal parser validates the final result. Only an overflowing integer at
# a known gauge sum is rewritten, leaving quoted counters and i64 fields exact.
pure wide_sums(text: Str) -> Result[Str, Error] {
  var output = ""
  var i = 0
  let length = text.count_chars()
  var path = []
  var pending = ""
  while i < length {
    let char = text[i..i + 1]
    if char == "\"" {
      let start = i
      i += 1
      var escaped = false
      var closed = false
      while i < length {
        let next = text[i..i + 1]
        i += 1
        if escaped { escaped = false } else if next == "\\" { escaped = true } else if next == "\"" { closed = true; break }
      }
      fail "unterminated JSON string" unless closed
      let token = text[start..i]
      output += token
      var after = i
      while after < length and text[after..after + 1] in " \t\r\n" { after += 1 }
      if after < length and text[after..after + 1] == ":" { pending = json.decode(token)?.require(Str)? }
    } else if char == "{" or char == "[" {
      path += [if char == "[" { "[]" } else { pending }]
      pending = ""
      output += char
      i += 1
    } else if char == "}" or char == "]" {
      fail "unbalanced JSON" if path.is_empty()
      path = path[..path.len() - 1]
      pending = ""
      output += char
      i += 1
    } else if char == "," {
      pending = ""
      output += char
      i += 1
    } else if char in "-0123456789" {
      let start = i
      while i < length and text[i..i + 1] in "0123456789+-.eE" { i += 1 }
      let number = text[start..i]
      output += number
      if pending == "sum" and gauge_path(path) and wide_integer(number) { output += ".0" }
      pending = ""
    } else {
      output += char
      i += 1
    }
  }
  Ok(output)
}

## Decode normally; recover only signed-i64 overflow at a persisted gauge sum.
export pure decode(text: Str) -> Result[Decoded, Error] {
  match json.decode(text) {
    Ok(value) => Ok(Decoded(value:, text:))
    Err(CodecError.Overflow {..}) => {
      let normalized = wide_sums(text)?
      Ok(Decoded(value: json.decode(normalized)?, text: normalized))
    }
    Err(error) => Err(error)
  }
}
