##! Column alignment and UTC timestamps for statsctl text.
## The reference decoder limits strings in UTF-16 code units.
export pure width(text: Str) -> Int {
  var units = 0
  for char in text {
    units = units + (if char.byte_len() == 4 { 2 } else { 1 })
  }
  units
}

## Render a receipt or collector time with millisecond precision.
export proc timestamp(ms: Int?) -> Result[Str, Error] {
  if let value = ms {
    # For a year past 9999, %Y starts with "+" under musl but not under macOS.
    let text = time.format_ms(value, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true)?.replace("+", with: "")
    let sign = if value >= 3093527980800000 { "+" } else if value >= 253402300800000 { "+0" } else { "" }
    return Ok(sign + text)
  }
  Ok("never")
}

## Normalize a number to the JSON shape JavaScript prints (whole numbers as integers).
export pure json_number(value: Float) -> Any {
  if value.abs() <= 9007199254740991.0 {
    if let Ok(whole) = value.floor() { if whole.float() == value { return whole } }
  }
  value
}

## Format a number with the fixed decimal rounding used in tables.
export pure fixed(value: Float, precision: Int) -> Result[Str, Error] {
  fail "unsupported fixed precision" if precision not in [0, 1, 2]
  return Ok(match precision { 0 => "0", 1 => "0.0", else => "0.00" }) when value == 0.0
  return Ok(json.encode(value)?) when value.abs() >= 1e21
  if value.abs() < 1000000000000000.0 {
    let integer = value.abs().floor()?.float()
    let fraction = value.abs() - integer
    return Ok(f"{value.round()?}") when precision == 0 and fraction == 0.5
    let tie = (precision == 1 and fraction in [0.25, 0.75]) or (precision == 2 and fraction in [0.125, 0.375, 0.625, 0.875])
    if tie {
      let scale = if precision == 1 { 10 } else { 100 }
      let scaled = (value * scale.float()).round()?
      let sign = if scaled < 0 { "-" } else { "" }
      let absolute = if scaled < 0 { 0 - scaled } else { scaled }
      let digits = f"{absolute % scale}"
      let padding = "0".repeat(precision - digits.byte_len())?
      return Ok(f"{sign}{absolute / scale}.{padding}{digits}")
    }
  }
  Ok(value.format(precision:))
}

## Align a rectangular table without padding its final column.
export proc table(rows: List[List[Str]]) -> Result[Unit, Error] {
  var widths = [0 for _ in rows[0]]
  for row in rows {
    for i in range(row.len()) {
      let count = width(row[i])
      if count > widths[i] { widths[i] = count }
    }
  }
  for row in rows {
    var line = ""
    for i in range(row.len() - 1) {
      line = line + row[i] + " ".repeat(widths[i] + 2 - width(row[i]))?
    }
    print (line + row[-1])
  }
  Ok()
}
