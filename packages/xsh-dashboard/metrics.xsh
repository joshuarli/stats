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
  [null for _ in range(table.rows)]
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
  [if user[i] != null and system[i] != null { (user[i] ?? 0.0) + (system[i] ?? 0.0) } else { null } for i in range(user.len())]
}

## Memory used as a percent of total.
export pure memory_used(table: history_decode.Table) -> List[Float?] {
  let total = cells(table, "mem.total")
  let available = cells(table, "mem.available")
  [format.percent_used(total[i], available[i]) for i in range(total.len())]
}

## Memory used in bytes.
export pure memory_used_bytes(table: history_decode.Table) -> List[Float?] {
  let total = cells(table, "mem.total")
  let available = cells(table, "mem.available")
  [if total[i] != null and available[i] != null { (total[i] ?? 0.0) - (available[i] ?? 0.0) } else { null } for i in range(total.len())]
}

## Receive plus transmit drop rates.
export pure net_drops(table: history_decode.Table) -> List[Float?] {
  let rx = cells(table, "rxDropsPerSec")
  let tx = cells(table, "txDropsPerSec")
  [if rx[i] != null { (rx[i] ?? 0.0) + (tx[i] ?? 0.0) } else { null } for i in range(rx.len())]
}

## Receive plus transmit error rates.
export pure net_errors(table: history_decode.Table) -> List[Float?] {
  let rx = cells(table, "rxErrorsPerSec")
  let tx = cells(table, "txErrorsPerSec")
  [if rx[i] != null and tx[i] != null { (rx[i] ?? 0.0) + (tx[i] ?? 0.0) } else { null } for i in range(rx.len())]
}

## Network drop, error and fault rates.
export type NetRates = {drops: List[Float?], errors: List[Float?], faults: List[Float?]}

## Network drop, error and fault rates from one pass over the table.
export pure net_rates(table: history_decode.Table, complete: Bool = false) -> NetRates {
  let rxd = cells(table, "rxDropsPerSec")
  let txd = cells(table, "txDropsPerSec")
  let rxe = cells(table, "rxErrorsPerSec")
  let txe = cells(table, "txErrorsPerSec")
  var drops: List[Float?] = []
  var errors: List[Float?] = []
  var faults: List[Float?] = []
  if complete {
    for i in range(rxd.len()) {
      let rd = rxd[i] ?? 0.0
      let td = txd[i] ?? 0.0
      let re = rxe[i] ?? 0.0
      let te = txe[i] ?? 0.0
      drops += [rd + td]
      errors += [re + te]
      faults += [rd + td + re + te]
    }
  } else {
    for i in range(rxd.len()) {
      let rd = rxd[i]
      let re = rxe[i]
      let te = txe[i]
      let drop_value = if rd == null { null } else { (rd ?? 0.0) + (txd[i] ?? 0.0) }
      let error_value = if re == null or te == null { null } else { (re ?? 0.0) + (te ?? 0.0) }
      drops += [drop_value]
      errors += [error_value]
      faults += [if drop_value == null or error_value == null { null } else { (drop_value ?? 0.0) + (error_value ?? 0.0) }]
    }
  }
  NetRates(drops:, errors:, faults:)
}

## Filesystem used share.
export pure used_share(table: history_decode.Table) -> List[Float?] {
  let total = cells(table, "total")
  let available = cells(table, "available")
  [format.percent_used(total[i], available[i]) for i in range(total.len())]
}

pure same_times(left: List[Int], right: List[Int]) -> Bool {
  if left.len() != right.len() { return false }
  if left == right { return true }
  for i in range(left.len()) {
    if left[i] != right[i] { return false }
  }
  true
}

pure strictly_increasing(times: List[Int]) -> Bool {
  if times.len() > 1 {
    for i in range(1, times.len()) {
      if times[i] <= times[i - 1] { return false }
    }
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
  let half = step_ms / 2
  var all_same = true
  for i in range(1, tracks.len()) {
    if !same_times(tracks[i].times, first.times) { all_same = false; break }
  }
  if all_same {
    var snapped: List[Int] = []
    var dense = true
    var ascending = true
    var gap_starts: List[Int] = []
    var gap_counts: List[Int] = []
    var last_slot = 0
    if !first.times.is_empty() {
      var previous = ((first.times[0] + half) / step_ms) * step_ms
      snapped += [previous]
      for i in range(1, first.times.len()) {
        let at = ((first.times[i] + half) / step_ms) * step_ms
        if at <= previous {
          dense = false
          ascending = false
        } else if at - previous != step_ms {
          dense = false
          let delta = (at - previous) / step_ms
          if ascending {
            gap_starts += [last_slot + 1]
            gap_counts += [delta - 1]
          }
          last_slot = last_slot + delta
        } else {
          last_slot = last_slot + 1
        }
        snapped += [at]
        previous = at
      }
    }
    if dense {
      var columns: List[List[Float?]] = []
      for track in tracks { columns += [track.values] }
      return Aligned(times: snapped, columns:)
    }
    if ascending {
      let low = snapped[0]
      let count = last_slot + 1
      let times = [low + i * step_ms for i in range(count)]
      var columns: List[List[Float?]] = []
      for track in tracks {
        let values = track.values
        var column: List[Float?] = []
        var value_pos = 0
        var grid_pos = 0
        for gi in range(gap_starts.len()) {
          let gap_start = gap_starts[gi]
          let gap_len = gap_counts[gi]
          let take = gap_start - grid_pos
          if take > 0 {
            column += values[value_pos..value_pos + take]
            value_pos = value_pos + take
            grid_pos = grid_pos + take
          }
          column += [null for _ in range(gap_len)]
          grid_pos = grid_pos + gap_len
        }
        let remaining = count - grid_pos
        if remaining > 0 { column += values[value_pos..value_pos + remaining] }
        columns += [column]
      }
      return Aligned(times:, columns:)
    }
    var low = snapped[0]
    var high = snapped[0]
    for at in snapped {
      if at < low { low = at }
      if at > high { high = at }
    }
    let count = (high - low) / step_ms + 1
    let times = [low + i * step_ms for i in range(count)]
    let slots = [(at - low) / step_ms for at in snapped]
    var columns: List[List[Float?]] = []
    for t in range(tracks.len()) {
      var column: List[Float?] = [null for _ in range(count)]
      let values = tracks[t].values
      for i in range(snapped.len()) { column[slots[i]] = values[i] }
      columns += [column]
    }
    return Aligned(times:, columns:)
  }
  var snapped_rows: List[List[Int]] = []
  for track in tracks {
    snapped_rows += [[((time + half) / step_ms) * step_ms for time in track.times]]
  }
  var low = 0
  var high = 0
  var seen = false
  for snapped in snapped_rows {
    for time in snapped {
      if !seen { low = time; high = time; seen = true } else {
        if time < low { low = time }
        if time > high { high = time }
      }
    }
  }
  if !seen {
    var columns: List[List[Float?]] = []
    for _ in tracks { columns += [[]] }
    return Aligned(times: [], columns:)
  }
  let count = (high - low) / step_ms + 1
  let times = [low + i * step_ms for i in range(count)]
  var columns: List[List[Float?]] = []
  for t in range(tracks.len()) {
    var column: List[Float?] = [null for _ in range(count)]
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
export pure sum_tracks(tracks: List[Track], complete: Bool = false) -> Track {
  if tracks.is_empty() { return Track(times: [], values: []) }
  let first = tracks[0]
  var shared = strictly_increasing(first.times)
  if shared {
    for i in range(1, tracks.len()) {
      if !same_times(tracks[i].times, first.times) { shared = false; break }
    }
  }
  if shared {
    if tracks.len() == 1 { return Track(times: first.times, values: first.values) }
    let columns = [track.values for track in tracks]
    let rows = first.times.len()
    var values: List[Float?] = [value for value in columns[0]]
    if complete {
      for ci in range(1, columns.len()) {
        let column = columns[ci]
        var merged: List[Float?] = []
        for i in range(rows) { merged += [(values[i] ?? 0.0) + (column[i] ?? 0.0)] }
        values = merged
      }
    } else {
      for ci in range(1, columns.len()) {
        let column = columns[ci]
        var merged: List[Float?] = []
        for i in range(rows) {
          let left = values[i]
          let right = column[i]
          if left == null { merged += [right] } else if right == null { merged += [left] } else { merged += [(left ?? 0.0) + (right ?? 0.0)] }
        }
        values = merged
      }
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

## Worst value across aligned columns with its range and latest present value.
export type WorstSummary = {values: List[Float?], low: Float?, high: Float?, last: Float?}

## Summarize the worst value across aligned columns.
export pure worst_summary(aligned: Aligned) -> WorstSummary {
  let columns = aligned.columns
  if columns.is_empty() {
    return WorstSummary(values: [], low: null, high: null, last: null)
  }
  var values: List[Float?] = if columns.len() == 1 { columns[0] } else { [value for value in columns[0]] }
  if columns.len() > 1 {
    let rows = aligned.times.len()
    for ci in range(1, columns.len()) {
      let column = columns[ci]
      values = [if values[i] == null { column[i] } else if column[i] == null { values[i] } else if (column[i] ?? 0.0) > (values[i] ?? 0.0) { column[i] } else { values[i] } for i in range(rows)]
    }
  }
  var low: Float? = null
  var high: Float? = null
  var last: Float? = null
  var present: List[Float] = []
  for value in values {
    if value != null { present += [value ?? 0.0] }
  }
  if !present.is_empty() {
    last = present[-1]
    let ordered = present |> sort()
    low = ordered[0]
    high = ordered[-1]
  }
  WorstSummary(values:, low:, high:, last:)
}

## One track holding the worst value across tracks on a shared aligned grid.
export pure worst_track(tracks: List[Track], step_ms: Int) -> Track {
  let aligned = align_tracks(tracks, step_ms)
  Track(times: aligned.times, values: worst_summary(aligned).values)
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
  let above = found_limits.direction == "above"
  var healths: List[Str?] = []
  for index in range(times.len()) {
    var worst_rank = -1
    for column in columns {
      if let value = column[index] {
        let rank = if above {
          if value >= found_limits.critical { 2 } else if value >= found_limits.elevated { 1 } else { 0 }
        } else {
          if value <= found_limits.critical { 2 } else if value <= found_limits.elevated { 1 } else { 0 }
        }
        if rank > worst_rank { worst_rank = rank }
      }
    }
    if worst_rank < 0 { healths += [null] } else if worst_rank == 2 { healths += ["critical"] } else if worst_rank == 1 { healths += ["elevated"] } else { healths += ["ok"] }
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

## Latest non-null health state of an already aligned monitor.
export pure monitor_state_aligned(aligned: Aligned, limits: format.Limits?) -> Str? {
  guard let found = limits else { return null }
  let above = found.direction == "above"
  var index = aligned.times.len() - 1
  while index >= 0 {
    var worst_rank = -1
    for column in aligned.columns {
      if let value = column[index] {
        let rank = if above {
          if value >= found.critical { 2 } else if value >= found.elevated { 1 } else { 0 }
        } else {
          if value <= found.critical { 2 } else if value <= found.elevated { 1 } else { 0 }
        }
        if rank > worst_rank { worst_rank = rank }
      }
    }
    if worst_rank == 2 { return "critical" }
    if worst_rank == 1 { return "elevated" }
    if worst_rank == 0 { return "ok" }
    index = index - 1
  }
  null
}

## Latest non-null health state of monitored tracks.
export pure monitor_state(tracks: List[Track], limits: format.Limits?, step_ms: Int) -> Str? {
  if limits == null or tracks.is_empty() { return null }
  monitor_state_aligned(align_tracks(tracks, step_ms), limits)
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
