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
  if let value = ms { return time.format_ms(value, "%Y-%m-%dT%H:%M:%S.%3NZ", utc: true) }
  Ok("never")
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
    print (line + row[row.len() - 1])
  }
  Ok()
}
