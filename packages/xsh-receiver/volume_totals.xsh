##! Exact decimal accumulation for disk sectors and network bytes.
use counters

## Optional byte totals in Node's wire order; null means the field was absent.
export type Totals = {diskReadBytes: Str?, diskWriteBytes: Str?, netRxBytes: Str?, netTxBytes: Str?}
## Accumulated sectors and bytes before conversion to wire totals.
export type Sum = {read: Str?, write: Str?, rx: Str?, tx: Str?}

## Start a volume accumulator with no observed fields.
export pure empty() -> Sum { Sum(read: null, write: null, rx: null, tx: null) }

pure add(old: Str?, next: Str?) -> Result[Str?, Error] {
  guard next != null else { return Ok(old) }
  fail "invalid volume counter" unless rx"\A(0|[1-9][0-9]*)\z".matches(next)
  Ok(counters.add(old ?? "0", next)?)
}

## Add optional disk sector counters without an integer-width limit.
export pure disk(sum: Sum, read: Str?, write: Str?) -> Result[Sum, Error] {
  Ok(Sum(read: add(sum.read, read)?, write: add(sum.write, write)?, rx: sum.rx, tx: sum.tx))
}

## Add optional network byte counters without an integer-width limit.
export pure network(sum: Sum, rx: Str?, tx: Str?) -> Result[Sum, Error] {
  Ok(Sum(read: sum.read, write: sum.write, rx: add(sum.rx, rx)?, tx: add(sum.tx, tx)?))
}

pure sectors(value: Str?) -> Result[Str?, Error] {
  guard value != null else { return Ok(null) }
  var result = value
  for _ in range(9) { result = counters.add(result, result)? }
  Ok(result)
}

## Convert sectors to bytes exactly, preserving the distinction between zero and absent.
export pure finish(sum: Sum) -> Result[Totals, Error] {
  Ok(Totals(diskReadBytes: sectors(sum.read)?, diskWriteBytes: sectors(sum.write)?, netRxBytes: sum.rx, netTxBytes: sum.tx))
}

## Serialize observed fields in the production order.
export pure serialize(value: Totals) -> Result[Str, Error] {
  let fields: List[Str] = collect {
    if let item = value.diskReadBytes { yield "\"diskReadBytes\":" + json.encode(item)? }
    if let item = value.diskWriteBytes { yield "\"diskWriteBytes\":" + json.encode(item)? }
    if let item = value.netRxBytes { yield "\"netRxBytes\":" + json.encode(item)? }
    if let item = value.netTxBytes { yield "\"netTxBytes\":" + json.encode(item)? }
  }
  Ok("{" + fields.join(",") + "}")
}
