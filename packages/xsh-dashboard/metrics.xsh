##! Table views, derived metrics, alignment and health evaluation over decoded histories.
use format
use history_decode

## A time axis with one numeric column.
export type Track = {times: List[Int], values: List[Float?]}
## Aligned tracks sharing one time axis.
export type Aligned = {times: List[Int], columns: List[List[Float?]]}
## A zoom window in epoch milliseconds.
export type Zoom = {fromMs: Int, toMs: Int}
## First and last row indices inside a window.
export type WindowIndex = {first: Int, last: Int}
## Summary statistics of finite values in a window.
export type WindowStats = {min: Float, avg: Float, max: Float, last: Float}
## Coverage-weighted mean and peak.
export type WindowMean = {mean: Float, peak: Float}
## One period outside limits.
export type Episode = {startIndex: Int, endIndex: Int?, criticalIndex: Int?, peak: Str, okSince: Int?}
## Health classifications and episodes for a chart.
export type Evaluation = {healths: List[Str?], episodes: List[Episode]}

## Column values by name, or all null when the column is absent.
export pure cells(table: history_decode.Table, name: Str) -> List[Float?] {
  if name in table.columns {
    return table.columns.get(name)?
  }
  var out: List[Float?] = []
  for _ in range(table.rows) { out += [null] }
  out
}

## Whether a column exists and has at least one present value.
export pure has(table: history_decode.Table, name: Str) -> Bool {
  if table.rows == 0 or name not in table.columns { return false }
  let values = table.columns.get(name)?
  for value in values {
    if value != null { return true }
  }
  false
}

## Last value of a column, including null.
export pure last_cell(values: List[Float?]) -> Float? {
  if values.is_empty() { return null }
  values[-1]
}

## Last non-null value of a column.
export pure last_value(values: List[Float?]) -> Float? {
  var index = values.len() - 1
  while index >= 0 {
    if let found = values[index] { return found }
    index = index - 1
  }
  null
}

## Sum user and system CPU percentages.
export pure cpu_used(table: history_decode.Table) -> List[Float?] {
  let user = cells(table, "cpu.user")
  let system = cells(table, "cpu.system")
  var out: List[Float?] = []
  for i in range(user.len()) {
    if let a = user[i] {
      if let b = system[i] { out += [a + b] } else { out += [null] }
    } else { out += [null] }
  }
  out
}

## Memory used as a percent of total.
export pure memory_used(table: history_decode.Table) -> List[Float?] {
  let total = cells(table, "mem.total")
  let available = cells(table, "mem.available")
  var out: List[Float?] = []
  for i in range(total.len()) {
    let value = format.percent_used(total[i], available[i])
    out += [value]
  }
  out
}

## Memory used in bytes.
export pure memory_used_bytes(table: history_decode.Table) -> List[Float?] {
  let total = cells(table, "mem.total")
  let available = cells(table, "mem.available")
  var out: List[Float?] = []
  for i in range(total.len()) {
    if let whole = total[i] {
      if let free = available[i] { out += [whole - free] } else { out += [null] }
    } else { out += [null] }
  }
  out
}

## Receive plus transmit drop rates.
export pure net_drops(table: history_decode.Table) -> List[Float?] {
  let rx = cells(table, "rxDropsPerSec")
  let tx = cells(table, "txDropsPerSec")
  var out: List[Float?] = []
  for i in range(rx.len()) {
    if let a = rx[i] { out += [a + (tx[i] ?? 0.0)] } else { out += [null] }
  }
  out
}

## Receive plus transmit error rates.
export pure net_errors(table: history_decode.Table) -> List[Float?] {
  let rx = cells(table, "rxErrorsPerSec")
  let tx = cells(table, "txErrorsPerSec")
  var out: List[Float?] = []
  for i in range(rx.len()) {
    if let a = rx[i] {
      if let b = tx[i] { out += [a + b] } else { out += [null] }
    } else { out += [null] }
  }
  out
}

## Drops plus errors per second.
export pure net_faults(table: history_decode.Table) -> List[Float?] {
  let drops = net_drops(table)
  let errors = net_errors(table)
  var out: List[Float?] = []
  for i in range(drops.len()) {
    if let a = drops[i] {
      if let b = errors[i] { out += [a + b] } else { out += [null] }
    } else { out += [null] }
  }
  out
}

## Filesystem used share.
export pure used_share(table: history_decode.Table) -> List[Float?] {
  let total = cells(table, "total")
  let available = cells(table, "available")
  var out: List[Float?] = []
  for i in range(total.len()) {
    out += [format.percent_used(total[i], available[i])]
  }
  out
}

pure same_times(left: List[Int], right: List[Int]) -> Bool {
  if left.len() != right.len() { return false }
  for i in range(left.len()) {
    if left[i] != right[i] { return false }
  }
  true
}

pure strictly_increasing(times: List[Int]) -> Bool {
  for i in range(times.len()) {
    if i > 0 and times[i] <= times[i - 1] { return false }
  }
  true
}

## Align tracks onto one time grid, snapping to step milliseconds when positive.
export pure align_tracks(tracks: List[Track], step_ms: Int) -> Aligned {
  if tracks.is_empty() { return Aligned(times: [], columns: []) }
  if step_ms <= 0 {
    var all_times: List[Int] = []
    for track in tracks { all_times += track.times }
    let times = all_times |> unique-by . |> sort()
    var columns: List[List[Float?]] = []
    for track in tracks {
      var by_time: Map[Float?] = {}
      for i in range(track.times.len()) {
        by_time[f"{track.times[i]}"] = track.values[i]
      }
      var values: List[Float?] = []
      for time in times {
        let key = f"{time}"
        if key in by_time {
          values += [by_time.get(key) ?? null]
        } else { values += [null] }
      }
      columns += [values]
    }
    return Aligned(times:, columns:)
  }
  let first = tracks[0]
  var all_same = true
  for track in tracks {
    if !same_times(track.times, first.times) { all_same = false }
  }
  var snapped_rows: List[List[Int]] = []
  for track in tracks {
    var snapped: List[Int] = []
    for time in track.times { snapped += [((time + step_ms / 2) / step_ms) * step_ms] }
    snapped_rows += [snapped]
  }
  if all_same {
    let snapped = snapped_rows[0]
    var dense = true
    for i in range(snapped.len()) {
      if i > 0 and snapped[i] - snapped[i - 1] != step_ms { dense = false }
    }
    if dense or snapped.is_empty() {
      var columns: List[List[Float?]] = []
      for track in tracks { columns += [track.values] }
      return Aligned(times: snapped, columns:)
    }
  }
  var low = -1
  var high = -1
  var seen = false
  for snapped in snapped_rows {
    for time in snapped {
      if !seen or time < low { low = time }
      if !seen or time > high { high = time }
      seen = true
    }
  }
  if !seen {
    var columns: List[List[Float?]] = []
    for _ in tracks { columns += [[]] }
    return Aligned(times: [], columns:)
  }
  let count = (high - low) / step_ms + 1
  var times: List[Int] = []
  for i in range(count) { times += [low + i * step_ms] }
  var columns: List[List[Float?]] = []
  for t in range(tracks.len()) {
    var column: List[Float?] = []
    for _ in range(count) { column += [null] }
    let snapped = snapped_rows[t]
    let values = tracks[t].values
    for i in range(snapped.len()) {
      let slot = (snapped[i] - low) / step_ms
      column[slot] = values[i]
    }
    columns += [column]
  }
  Aligned(times:, columns:)
}

## Sum tracks ignoring absent cells, keeping gap times.
export pure sum_tracks(tracks: List[Track]) -> Track {
  if tracks.is_empty() { return Track(times: [], values: []) }
  let first = tracks[0]
  var shared = strictly_increasing(first.times)
  for track in tracks {
    if !same_times(track.times, first.times) { shared = false }
  }
  if shared {
    var values: List[Float?] = []
    for row in range(first.times.len()) {
      var total: Float? = null
      for track in tracks {
        if let value = track.values[row] {
          total = (total ?? 0.0) + value
        }
      }
      values += [total]
    }
    return Track(times: first.times, values:)
  }
  var times: List[Int] = []
  var totals: Map[Float?] = {}
  for track in tracks {
    for i in range(track.times.len()) {
      let time = track.times[i]
      let key = f"{time}"
      if key not in totals {
        times += [time]
        totals[key] = null
      }
      if let value = track.values[i] {
        let known = totals.get(key) ?? null
        totals[key] = (known ?? 0.0) + value
      }
    }
  }
  let ordered = times |> unique-by . |> sort()
  var values: List[Float?] = []
  for time in ordered {
    values += [totals.get(f"{time}") ?? null]
  }
  Track(times: ordered, values:)
}

## One track holding the worst value across tracks on a shared aligned grid.
export pure worst_track(tracks: List[Track], step_ms: Int) -> Track {
  let aligned = align_tracks(tracks, step_ms)
  var values: List[Float?] = []
  for index in range(aligned.times.len()) {
    var worst: Float? = null
    for column in aligned.columns {
      if let value = column[index] {
        if worst == null or value > (worst ?? value) { worst = value }
      }
    }
    values += [worst]
  }
  Track(times: aligned.times, values:)
}

## Row range inside a zoom window.
export pure window_indexes(times: List[Int], zoom: Zoom?) -> WindowIndex {
  if times.is_empty() { return WindowIndex(first: 0, last: -1) }
  if zoom == null { return WindowIndex(first: 0, last: times.len() - 1) }
  var first = times.len()
  for i in range(times.len()) {
    if first == times.len() and times[i] >= zoom.fromMs { first = i }
  }
  var last = times.len() - 1
  while last >= 0 and times[last] > zoom.toMs { last = last - 1 }
  WindowIndex(first:, last:)
}

## Clip tracks to a zoom window.
export pure window_tracks(tracks: List[Track], zoom: Zoom?) -> List[Track] {
  if zoom == null { return tracks }
  var out: List[Track] = []
  for track in tracks {
    let range_index = window_indexes(track.times, zoom)
    if range_index.last < range_index.first {
      out += [Track(times: [], values: [])]
    } else {
      out += [Track(times: track.times[range_index.first..range_index.last + 1], values: track.values[range_index.first..range_index.last + 1])]
    }
  }
  out
}

## Summary statistics over finite values in row range.
export pure window_stats(values: List[Float?], first: Int, last: Int) -> WindowStats? {
  var low = 0.0
  var high = 0.0
  var sum = 0.0
  var count = 0
  var latest = 0.0
  let start = if first < 0 { 0 } else { first }
  let end = if last > values.len() - 1 { values.len() - 1 } else { last }
  return null when end < start
  for index in range(start, end + 1) {
    if let value = values[index] {
      if count == 0 { low = value; high = value } else {
        if value < low { low = value }
        if value > high { high = value }
      }
      sum = sum + value
      count = count + 1
      latest = value
    }
  }
  if count == 0 { return null }
  WindowStats(min: low, avg: sum / count.float(), max: high, last: latest)
}

## Coverage-weighted mean and peak over row range.
export pure window_mean(values: List[Float?], coverage: List[Float?], first: Int, last: Int) -> WindowMean? {
  var weighted = 0.0
  var weight = 0.0
  var peak = 0.0
  var found = false
  let start = if first < 0 { 0 } else { first }
  let end = if last > values.len() - 1 { values.len() - 1 } else { last }
  return null when end < start
  for index in range(start, end + 1) {
    if let value = values[index] {
      let raw = coverage[index]
      let extent = if raw == null or (raw ?? 0.0) <= 0.0 { 1.0 } else { raw ?? 1.0 }
      weighted = weighted + value * extent
      weight = weight + extent
      if !found or value > peak { peak = value }
      found = true
    }
  }
  if !found or weight == 0.0 { return null }
  WindowMean(mean: weighted / weight, peak: peak)
}

## Times where uptime decreased, marking host reboots.
export pure reboot_times(times: List[Int], uptime_ms: List[Float?]) -> List[Int] {
  var reboots: List[Int] = []
  var previous: Float? = null
  for row in range(times.len()) {
    if let uptime = uptime_ms[row] {
      if previous != null and uptime < (previous ?? uptime) { reboots += [times[row]] }
      previous = uptime
    }
  }
  reboots
}

## Classify every aligned column against limits and group episodes.
export pure evaluate(times: List[Int], columns: List[List[Float?]], limits: format.Limits?) -> Evaluation {
  if limits == null { return Evaluation(healths: [], episodes: []) }
  let found_limits = limits ?? format.LIMITS_CPU
  var healths: List[Str?] = []
  for index in range(times.len()) {
    var worst: Str? = null
    for column in columns {
      worst = format.worse_health(worst, format.health_of(column[index], found_limits))
    }
    healths += [worst]
  }
  var episodes: List[Episode] = []
  var active = false
  var start_index = 0
  var critical_index: Int? = null
  var peak = "elevated"
  var ok_since: Int? = null
  for index in range(healths.len()) {
    guard let health = healths[index] else { continue }
    if health == "ok" {
      if !active { continue }
      if ok_since == null { ok_since = index }
      let since = ok_since ?? index
      if times[index] - times[since] >= 300000 {
        episodes += [Episode(startIndex: start_index, endIndex: since, criticalIndex: critical_index, peak: peak, okSince: null)]
        active = false
        critical_index = null
        peak = "elevated"
        ok_since = null
      }
      continue
    }
    if !active {
      active = true
      start_index = index
      critical_index = null
      peak = "elevated"
    }
    ok_since = null
    if health == "critical" {
      peak = "critical"
      if critical_index == null { critical_index = index }
    }
  }
  if active {
    episodes += [Episode(startIndex: start_index, endIndex: null, criticalIndex: critical_index, peak: peak, okSince: ok_since)]
  }
  Evaluation(healths:, episodes:)
}

## Latest non-null health state of monitored tracks.
export pure monitor_state(tracks: List[Track], limits: format.Limits?, step_ms: Int) -> Str? {
  if limits == null or tracks.is_empty() { return null }
  let aligned = align_tracks(tracks, step_ms)
  let evaluation = evaluate(aligned.times, aligned.columns, limits)
  var index = evaluation.healths.len() - 1
  while index >= 0 {
    if let health = evaluation.healths[index] { return health }
    index = index - 1
  }
  null
}

## Track values that have at least one present cell.
export pure reported_track(tracks: List[Track]) -> Bool {
  for track in tracks {
    for value in track.values {
      if value != null { return true }
    }
  }
  false
}

## Highest present value in a list.
export pure peak_of(values: List[Float?]) -> Float? {
  var peak: Float? = null
  for value in values {
    if let found = value {
      if peak == null or found > (peak ?? found) { peak = found }
    }
  }
  peak
}
