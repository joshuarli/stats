##! Accumulate Linux pressure, filesystem and block minute data.
use block_metrics
use counters
use filesystem_metrics
use psi_metrics
use sample_record

enum Resource { Cpu, Memory, Io }
type Group = {resource: Resource, some10: Float, some60: Float, some300: Float, samples: Int, full10: Float, full60: Float, full300: Float, full_samples: Int}

## Accumulated Linux metrics in source order.
export type State = {groups: List[Group], filesystems: List[List[filesystem_metrics.Filesystem]?], block: block_metrics.Block?}

## Empty Linux accumulators for a new bucket.
export pure empty() -> State { State(groups: [], filesystems: [], block: null) }

## Encode finite gauge sums with Node's decimal notation.
export pure number_json(value: Float) -> Str {
  let negative = value < 0.0
  let magnitude = if negative { -value } else { value }
  let sign = if negative { "-" } else { "" }
  let digits = f"{magnitude}"
  return sign + digits when digits.byte_len() <= 21
  var end = digits.byte_len()
  while end > 1 and digits[end - 1..end] == "0" { end -= 1 }
  let exponent = digits.byte_len() - 1
  return f"{sign}{digits[0..1]}e+{exponent}" when end == 1
  f"{sign}{digits[0..1]}.{digits[1..end]}e+{exponent}"
}

pure group_add(groups: List[Group], resource: Resource, value: psi_metrics.Group?) -> List[Group] {
  return groups when value == null
  var result = groups
  var index = -1
  for i in range(result.len()) { if result[i].resource == resource { index = i; break } }
  if index == -1 {
    result += [Group(resource:, some10: 0.0, some60: 0.0, some300: 0.0, samples: 0, full10: 0.0, full60: 0.0, full300: 0.0, full_samples: 0)]
    index = result.len() - 1
  }
  let old = result[index]
  var full10 = old.full10
  var full60 = old.full60
  var full300 = old.full300
  var full_samples = old.full_samples
  if value.full10 != null and value.full60 != null and value.full300 != null {
    full10 += value.full10 as Float
    full60 += value.full60 as Float
    full300 += value.full300 as Float
    full_samples += 1
  }
  result[index] = Group(resource:, some10: old.some10 + value.some10 as Float, some60: old.some60 + value.some60 as Float, some300: old.some300 + value.some300 as Float, samples: old.samples + 1, full10:, full60:, full300:, full_samples:)
  result
}

pure minimum(a: Str, b: Str) -> Result[Str, Error] {
  if counters.decimal_difference(a, b)? == null { Ok(a) } else { Ok(b) }
}

pure maximum(a: Str, b: Str) -> Result[Str, Error] {
  if counters.decimal_difference(a, b)? == null { Ok(b) } else { Ok(a) }
}

pure add_block(prior: block_metrics.Block?, value: block_metrics.Block) -> Result[block_metrics.Block?, Error] {
  fail "invalid block histogram" unless block_metrics.valid(value)
  return prior when value.count == "0"
  return value when prior == null
  let buckets: List[Str] = collect { for i in range(16) { yield counters.add(prior.buckets[i], value.buckets[i])? } }
  Ok(block_metrics.Block(buckets:, count: counters.add(prior.count, value.count)?, totalUs: counters.add(prior.totalUs, value.totalUs)?, minUs: minimum(prior.minUs, value.minUs)?, maxUs: maximum(prior.maxUs, value.maxUs)?))
}

## Validate and accumulate one stored sample.
export pure advance(state: State, sample: sample_record.Sample, raw: Record) -> Result[State, Error] {
  var groups = state.groups
  fail "invalid psi" if "psi" in raw and sample.psi == null
  if sample.psi != null {
    let fields = raw.get("psi")?.require(Record)?
    fail "invalid psi" unless psi_metrics.valid(sample.psi, fields)
    groups = group_add(groups, .Cpu, sample.psi.cpu)
    groups = group_add(groups, .Memory, sample.psi.memory)
    groups = group_add(groups, .Io, sample.psi.io)
  }
  fail "invalid filesystems" if "filesystems" in raw and sample.filesystems == null
  if sample.filesystems != null { fail "invalid filesystems" unless filesystem_metrics.valid(sample.filesystems) }
  fail "invalid block" if "block" in raw and sample.block == null
  var histogram = state.block
  if sample.block != null { histogram = add_block(histogram, sample.block)? }
  Ok(State(groups:, filesystems: [@state.filesystems, sample.filesystems], block: histogram))
}

pure gauge(value: Float, count: Int) -> Str {
  let sum = number_json(value)
  f"{{\"sum\":{sum},\"count\":{count}}}"
}

## Render PSI in Node's first-resource and first-field order.
export pure psi(state: State) -> Result[Str, Error] {
  let entries: List[Str] = collect {
    for group in state.groups {
      let name = match group.resource { Cpu => "cpu", Memory => "memory", Io => "io" }
      let a = gauge(group.some10, group.samples)
      let b = gauge(group.some60, group.samples)
      let c = gauge(group.some300, group.samples)
      var fields = f"\"some10\":{a},\"some60\":{b},\"some300\":{c}"
      if group.full_samples > 0 {
        let x = gauge(group.full10, group.full_samples)
        let y = gauge(group.full60, group.full_samples)
        let z = gauge(group.full300, group.full_samples)
        fields += f",\"full10\":{x},\"full60\":{y},\"full300\":{z}"
      }
      yield f"\"{name}\":{{{fields}}}"
    }
  }
  Ok("{" + entries.join(",") + "}")
}

## Render filesystem gauges in first-seen path order.
export pure filesystems(state: State) -> Result[Str, Error] {
  let values = filesystem_metrics.gauges(state.filesystems)?
  let fields: List[Str] = collect {
    for item in values {
      let id = json.encode(item.id)?
      let total = gauge(item.total, item.count)
      let available = gauge(item.available, item.count)
      yield f"{id}:{{\"total\":{total},\"available\":{available}}}"
    }
  }
  Ok("{" + fields.join(",") + "}")
}

## Render the optional interval histogram using exact decimal totals.
export pure block(state: State) -> Result[Str, Error] {
  let value = state.block
  return "" when value == null
  let buckets = json.encode(value.buckets)?
  Ok(f""",\"block\":{{\"buckets\":{buckets},\"count\":\"{value.count}\",\"totalUs\":\"{value.totalUs}\",\"minUs\":\"{value.minUs}\",\"maxUs\":\"{value.maxUs}\"}}""")
}
