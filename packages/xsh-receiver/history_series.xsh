##! Host device histories sampled against one step per metric family.
use history_data
use history_frame
use history_order

pure series(points: List[history_data.Point], fields: List[Str], stride: Int) -> history_frame.Series {
  let sampled = [points[i] for i in range(points.len()) if i % stride == 0]
  let columns: List[history_frame.Column] = collect {
    yield history_frame.Column("atMs", false, [point.at_ms.float() for point in sampled])
    for i in range(fields.len()) {
      let values = [history_data.rounded(point.values[i]) for point in sampled]
      yield history_frame.Column(fields[i], false, values) when values |> any { |value| value != null }
    }
  }
  let last = points[-1]
  history_frame.Series(id: last.id, name: last.name, columns:)
}

## Group ordered points, using the final device name even if downsampling skips it.
export pure project(points: List[history_data.Point], fields: List[Str], interval: Int) -> Result[history_frame.Group, Error] {
  guard points |> all { .values.len() == fields.len() } else { fail "history device field count mismatch" }
  let grouped = points |> group-by .id
  let longest = grouped |> map .items.len() |> max()
  let stride = history_data.stride(longest ?? 0)
  fail "history step outside safe range" if interval <= 0 or interval > 9007199254740991 / stride
  let by_id = {key: items for {key, items} in grouped}
  let rows = [series(by_id.get(id)?, fields, stride) for id in history_order.ids(by_id.keys())?]
  Ok(history_frame.Group(interval * stride, rows))
}
