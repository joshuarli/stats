##! Ordering device IDs as the incumbent Node receiver does under en-US collation.

## IDs whose relative order is not qualified by this implementation.
export error HistoryOrderError = Unsupported

type Keyed = {name: Str, key: Str}

const PRIMARY = " _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$0123456789abcdefghijklmnopqrstuvwxyz"
const KEY_CHARS = "!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz"

pure key(name: Str) -> Result[Str, Error] {
  var primary = ""
  var case_order = ""
  for i in range(name.count_chars()) {
    let char = name[i..i + 1]
    let lower = char.lower()
    guard let rank = PRIMARY.find(lower) else { return Err(HistoryOrderError.Unsupported("unsupported device ID ordering")) }
    primary += KEY_CHARS[rank..rank + 1]
    case_order += if char == lower { "a" } else { "b" }
  }
  Ok(primary + "\x01" + case_order)
}

## Sort printable ASCII device IDs by Node's en-US localeCompare. Equal IDs need
## no collation, so any identical non-ASCII or control IDs can pass unchanged.
## Differing IDs outside printable ASCII fail closed rather than guessing Unicode order.
export pure ids(names: List[Str]) -> Result[List[Str], Error] {
  if names.is_empty() { return Ok([]) }
  if names |> all { |name| name == names[0] } { return Ok(names) }
  var entries: List[Keyed] = []
  for name in names { entries += [Keyed(name:, key: key(name)?)] }
  Ok([entry.name for entry in entries |> sort-by .key])
}
