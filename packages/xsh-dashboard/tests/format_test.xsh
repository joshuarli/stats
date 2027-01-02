##! Formatting parity against outputs recorded from the reference TypeScript implementation.
use format

const MS = 1793832352000

type NumberCase = {value: Any, percent: Str, bytes: Str, rate: Str, count: Str, watts: Str, microseconds: Str, milliseconds: Str}
type ElapsedCase = {value: Any, text: Str}
type AgeCase = {delta: Int, text: Str}
type DateCase = {label: Str, text: Str}
type DurationCase = {value: Int, text: Str}
type UsedCase = {total: Any, available: Any, value: Any}
type Cases = {numbers: List[NumberCase], elapsed: List[ElapsedCase], ages: List[AgeCase], dates: List[DateCase], duration: List[DurationCase], percentUsed: List[UsedCase]}

proc package_file(relative: Str) -> Result[Path, Error] {
  let here = module.path()?.parent() ?? p"packages/xsh-dashboard"
  let root = here.parent()
  Ok(root / relative)
}

pure as_float(value: Any) -> Result[Float, Error] {
  match value.require(Int) {
    Ok(found) => Ok(found.float())
    Err(_) => value.require(Float)
  }
}

test reference_numbers_match_format_helpers {
  let file = package_file("fixtures/reference/format_cases.json")?
  let cases = json.decode(file.read_text()?)?.require(Cases)?
  for item in cases.numbers {
    let value = as_float(item.value)?
    assert format.percent(value) == item.percent, f"percent {value}"
    assert format.bytes_text(value) == item.bytes, f"bytes {value}"
    assert format.rate(value) == item.rate, f"rate {value}"
    assert format.count(value) == item.count, f"count {value}"
    assert format.watts(value) == item.watts, f"watts {value}"
    assert format.microseconds(value) == item.microseconds, f"microseconds {value}"
    assert format.milliseconds(value) == item.milliseconds, f"milliseconds {value}"
  }
  for item in cases.elapsed {
    let value = as_float(item.value)?
    assert format.elapsed(value) == item.text, f"elapsed {value}"
  }
  for item in cases.ages {
    assert format.age(MS - item.delta, MS) == item.text, f"age {item.delta}"
  }
  for item in cases.dates {
    let actual = match item.label {
      "dateTime" => format.date_time(MS)
      "clock" => format.clock(MS)
      "axis-1h" => format.axis_time(MS, 3600000)
      "axis-24h" => format.axis_time(MS, 86400000)
      else => format.axis_time(MS, 604800000)
    }
    assert actual == item.text, f"date {item.label}"
  }
  for item in cases.duration {
    assert format.duration_ms(item.value.float()) == item.text, f"duration {item.value}"
  }
  for item in cases.percentUsed {
    let total = as_float(item.total)?
    let available = as_float(item.available)?
    let actual = format.percent_used(total, available)
    if item.value == null {
      assert actual == null
    } else {
      let expected = as_float(item.value)?
      assert actual == expected, f"percent_used {total} {available}"
    }
  }
}
