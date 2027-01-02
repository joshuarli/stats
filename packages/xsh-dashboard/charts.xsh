##! Server-rendered SVG charts, sparklines and accessible data tables.
use format
use html
use metrics

const PLOT_W = 1000.0
const PLOT_H = 128.0
const MAX_POINTS = 160
const SPARK_W = 160
const SPARK_H = 40

type LimitLevel = {value: Float, tone: Str}
type AreaPath = {area: Str, path: Str, points: Str}
type YTick = {y: Float, text: Str}
type EventLabel = {x: Float, text: Str, count: Int}
const TIME_STEPS: List[Int] = [1000, 5000, 15000, 60000, 300000, 600000, 900000, 1800000, 3600000, 7200000, 14400000, 21600000, 43200000, 86400000, 172800000, 432000000]

pure chart_x(time: Int, from_ms: Int, to_ms: Int) -> Float {
  let span = if to_ms <= from_ms { 1.0 } else { (to_ms - from_ms).float() }
  let frac = (time - from_ms).float() / span
  let clamped = if frac < 0.0 { 0.0 } else if frac > 1.0 { 1.0 } else { frac }
  clamped * PLOT_W
}

pure chart_y(value: Float, low: Float, high: Float) -> Float {
  let span = if high <= low { 1.0 } else { high - low }
  (1.0 - (value - low) / span) * PLOT_H
}

## Value formatter used by charts and service summaries.
export enum Format { Percent, Count, ByteSize, Rate, PerSecond, Watts, Microseconds, Milliseconds, Elapsed, Cores }

## Format a chart value according to its unit.
export pure format_value(kind: Format, value: Float?) -> Str {
  if value == null { return format.ONE }
  match kind {
    Percent => format.percent(value)
    Count => format.count(value)
    ByteSize => format.bytes_text(value)
    Rate => format.rate(value)
    PerSecond => format.per_second(value)
    Watts => format.watts(value)
    Microseconds => format.microseconds(value)
    Milliseconds => format.milliseconds(value)
    Elapsed => format.elapsed(value)
    Cores => cores_value(value ?? 0.0) + " cores"
  }
}

## Render CPU cores with two decimals, or <0.01 for tiny nonzero values.
export pure cores_value(value: Float) -> Str {
  if value > 0.0 and value < 0.01 { return "<0.01" }
  value.format(precision: 2)
}

## A time series passed to a chart builder.
export type RawSeries = {label: Str, color: Str, track: metrics.Track, scored: Bool, dashed: Bool, mirror: Bool, join_gaps: Bool}
## An aligned series ready for rendering.
export type ChartSeries = {label: Str, color: Str, values: List[Float?], scored: Bool, dashed: Bool, mirror: Bool, join_gaps: Bool}
## A marker drawn inside a chart.
export type ChartEvent = {atMs: Int, label: Str}
## Everything a server-rendered chart needs.
export type ChartSpec = {key: Str, label: Str, aria: Str, times: List[Int], series: List[ChartSeries], format: Format, limits: format.Limits?, min: Float?, max: Float?, area: Bool, time_axis: Bool, show_stats: Bool, events: List[ChartEvent], from_ms: Int, to_ms: Int, min_zoom_ms: Int}
## One sparkline track.
export type SparkTrack = {values: List[Float?], class: Str, mirror: Bool}
## Everything a sparkline needs.
export type SparkSpec = {label: Str, tracks: List[SparkTrack], times: List[Int]?, window: metrics.Zoom?, zero_based: Bool, low: Float?, high: Float?, limits: format.Limits?, health: Str?, extra_class: Str}

pure coord(value: Float) -> Str {
  value.format(precision: 2)
}

pure nice_ceiling(value: Float) -> Float {
  if value <= 0.0 { return 1.0 }
  var magnitude = 1.0
  while value / magnitude >= 10.0 { magnitude = magnitude * 10.0 }
  while value / magnitude < 1.0 { magnitude = magnitude / 10.0 }
  let scaled = value / magnitude
  let pick = if scaled <= 1.0 { 1.0 } else if scaled <= 2.0 { 2.0 } else if scaled <= 5.0 { 5.0 } else { 10.0 }
  pick * magnitude
}

pure y_ticks(low: Float, high: Float, mirrored: Bool, kind: Format) -> List[YTick] {
  let target = if mirrored { high / 2.5 } else { (high - low) / 4.0 }
  let binary = match kind { ByteSize => true, Rate => true, else => false }
  var unit = 1.0
  if binary { while target / unit >= 1024.0 { unit = unit * 1024.0 } }
  let step = nice_ceiling(target / unit) * unit
  var ticks: List[YTick] = []
  var index = -((-low / step + 0.000001).floor() ?? 0)
  while index.float() * step <= high + step * 0.000001 {
    let value = index.float() * step
    let text = format_value(kind, if mirrored { value.abs() } else { value })
    if ticks.is_empty() or ticks[-1].text != text { ticks += [YTick(y: chart_y(value, low, high), text:)] }
    index = index + 1
  }
  ticks
}

## Time labels positioned as percentages of the plot width.
export pure time_labels(from_ms: Int, to_ms: Int, y: Int) -> Str {
  let span = if to_ms <= from_ms { 1 } else { to_ms - from_ms }
  var step = TIME_STEPS[-1]
  for candidate in TIME_STEPS {
    if span / candidate <= 7 { step = candidate; break }
  }
  while span / step > 7 { step = step * 2 }
  var out: List[Str] = []
  var index = 0
  var time = (from_ms + step - 1) / step * step
  while time <= to_ms {
    let share = (time - from_ms).float() / span.float() * 100.0
    let anchor = if share > 95.0 { "end" } else if share < 2.0 { "start" } else { "middle" }
    let spare = if span > 129600000 and index % 3 != 0 { " chart-x-spare" } else { "" }
    out += [f"<text class=\"chart-x-label{spare}\" x=\"{coord(share)}%\" y=\"{y}\" text-anchor=\"{anchor}\" data-ms=\"{time}\" data-span=\"{span}\">{format.axis_time(time, span)}</text>"]
    time = time + step
    index = index + 1
  }
  out.join("")
}

type SampledColumns = {times: List[Int], columns: List[List[Float?]]}

pure downsample_columns(times: List[Int], columns: List[List[Float?]], max_points: Int) -> SampledColumns {
  let count = times.len()
  if count <= max_points or count == 0 {
    return SampledColumns(times:, columns:)
  }
  let stride = (count + max_points - 1) / max_points
  var out_times: List[Int] = []
  var tstart = 0
  while tstart < count {
    let tend = if tstart + stride > count { count } else { tstart + stride }
    out_times += [times[tend - 1]]
    tstart = tend
  }
  var out_columns: List[List[Float?]] = []
  for column in columns {
    var out: List[Float?] = []
    var start = 0
    while start < count {
      let end = if start + stride > count { count } else { start + stride }
      let first_raw = column[start]
      if first_raw == null {
        out += [null]
        start = end
        continue
      }
      let first_value = first_raw ?? 0.0
      var best = first_value
      var best_abs = first_value.abs()
      var all_present = true
      for i in range(start + 1, end) {
        let raw = column[i]
        if raw == null { all_present = false; break }
        let value = raw ?? 0.0
        let magnitude = value.abs()
        if magnitude > best_abs { best = value; best_abs = magnitude }
      }
      out += [if all_present { best } else { null }]
      start = end
    }
    out_columns += [out]
  }
  SampledColumns(times: out_times, columns: out_columns)
}

## Align, downsample and describe one chart.
export pure build_chart(key: Str, label: Str, raw: List[RawSeries], step_ms: Int, format_kind: Format, limits: format.Limits?, min: Float?, max: Float?, area: Bool, time_axis: Bool, show_stats: Bool, events: List[ChartEvent], zoom: metrics.Zoom?, frame_from: Int?, frame_to: Int?, min_zoom_ms: Int) -> ChartSpec {
  let tracks = [entry.track for entry in raw]
  let aligned = metrics.align_tracks(tracks, step_ms)
  var times = aligned.times
  var columns = aligned.columns
  if zoom != null {
    let range_index = metrics.window_indexes(times, zoom)
    if range_index.last < range_index.first {
      times = []
      for c in range(columns.len()) { columns[c] = [] }
    } else {
      times = times[range_index.first..range_index.last + 1]
      for c in range(columns.len()) { columns[c] = columns[c][range_index.first..range_index.last + 1] }
    }
  }
  let sampled = downsample_columns(times, columns, MAX_POINTS)
  let final_times = sampled.times
  let final_columns = sampled.columns
  var series: List[ChartSeries] = []
  for i in range(raw.len()) {
    let entry = raw[i]
    series += [ChartSeries(label: entry.label, color: entry.color, values: final_columns[i], scored: entry.scored, dashed: entry.dashed, mirror: entry.mirror, join_gaps: entry.join_gaps)]
  }
  let from_ms = if zoom != null { (zoom ?? metrics.Zoom(fromMs: 0, toMs: 1)).fromMs } else if frame_from != null and frame_to != null { frame_from ?? 0 } else if !final_times.is_empty() { final_times[0] } else { 0 }
  let to_ms = if zoom != null { (zoom ?? metrics.Zoom(fromMs: 0, toMs: 1)).toMs } else if frame_from != null and frame_to != null { frame_to ?? 1 } else if !final_times.is_empty() { final_times[-1] } else { 1 }
  let latest = if series.is_empty() { "no samples" } else { f"{series[0].label} {format_value(format_kind, metrics.last_value(series[0].values))}" }
  ChartSpec(key:, label:, aria: f"{label}; latest {latest}", times: final_times, series:, format: format_kind, limits:, min:, max:, area:, time_axis:, show_stats:, events:, from_ms:, to_ms:, min_zoom_ms:)
}

pure series_path(xs: List[Str], values: List[Float?], low: Float, high: Float, mirrored: Bool, join_gaps: Bool, fill_area: Bool) -> AreaPath {
  let baseline = coord(chart_y(if low < 0.0 and high > 0.0 { 0.0 } else { low }, low, high))
  var lone_points: List[Str] = []
  var run_length = 0
  var line_paths: List[Str] = []
  var line_parts: List[Str] = []
  var last_point = ""
  var area_paths: List[Str] = []
  var area_points: List[Str] = []
  var first_x = ""
  var last_x = ""
  for i in range(values.len()) {
    if let raw_value = values[i] {
      let value = if mirrored { -raw_value } else { raw_value }
      let point = xs[i] + "," + coord(chart_y(value, low, high))
      run_length = run_length + 1
      if line_parts.is_empty() { line_parts += ["M" + point] } else { line_parts += ["L" + point] }
      last_point = point
      if fill_area {
        if area_points.is_empty() { first_x = xs[i] }
        last_x = xs[i]
        area_points += [point]
      }
    } else {
      if run_length > 0 {
        if line_parts.len() == 1 { lone_points += [line_parts[0] + "h0"] } else { line_paths += [line_parts.join(" ")] }
        line_parts = []
        run_length = 0
        if join_gaps and last_point != "" { line_parts += ["M" + last_point] }
      }
      if fill_area and !area_points.is_empty() and !join_gaps {
        area_paths += [f"M{first_x},{baseline} L" + area_points.join(" L") + f" L{last_x},{baseline} Z"]
        area_points = []
      }
    }
  }
  if run_length > 0 {
    if line_parts.len() == 1 { lone_points += [line_parts[0] + "h0"] } else { line_paths += [line_parts.join(" ")] }
  }
  if fill_area and !area_points.is_empty() {
    area_paths += [f"M{first_x},{baseline} L" + area_points.join(" L") + f" L{last_x},{baseline} Z"]
  }
  AreaPath(area: area_paths.join(" "), path: line_paths.join(" "), points: lone_points.join(" "))
}

pure health_mark_html(health: Str?) -> Str {
  guard let state = health else { return "" }
  let glyph = format.health_glyph(state)
  let label = format.health_label(state)
  let text_class = if state == "ok" { "sr-only" } else { "health-text" }
  f"<span class=\"health health-{html.escape(state)}\"><span class=\"health-icon\" aria-hidden=\"true\">{html.escape(glyph)}</span><span class=\"{text_class}\">{html.escape(label)}</span></span>"
}

pure episode_title(episode: metrics.Episode, times: List[Int]) -> Str {
  if times.is_empty() { return "" }
  let start_index = if episode.startIndex < 0 { 0 } else if episode.startIndex > times.len() - 1 { times.len() - 1 } else { episode.startIndex }
  let end_index = if episode.endIndex == null { times.len() - 1 } else if (episode.endIndex ?? 0) < 0 { 0 } else if (episode.endIndex ?? 0) > times.len() - 1 { times.len() - 1 } else { episode.endIndex ?? 0 }
  let lasted = format.duration_ms((times[end_index] - times[start_index]).float())
  let ongoing = if episode.endIndex == null { " · ongoing" } else { "" }
  f"{format.health_label(episode.peak)} for {lasted}{ongoing}"
}

## Render one chart with its legend, data table and crosshair target.
export pure render_chart(spec: ChartSpec) -> Str {
  let mirrored = spec.series |> any { .mirror }
  var has_data = false
  var low_seen = false
  var low_value = 0.0
  var high_value = 0.0
  for series in spec.series {
    var present: List[Float] = []
    for raw in series.values {
      if raw != null {
        let value = raw ?? 0.0
        present += [if series.mirror { -value } else { value }]
      }
    }
    if !present.is_empty() {
      has_data = true
      let ordered = present |> sort()
      let series_low = ordered[0]
      let series_high = ordered[-1]
      if !low_seen {
        low_value = series_low
        high_value = series_high
        low_seen = true
      } else {
        if series_low < low_value { low_value = series_low }
        if series_high > high_value { high_value = series_high }
      }
    }
  }
  var low = spec.min ?? 0.0
  var high = spec.max ?? 1.0
  if mirrored {
    let reach_raw = (if low_value.abs() > high_value.abs() { low_value.abs() } else { high_value.abs() })
    let reach = if reach_raw > 0.0 { reach_raw * 1.08 } else { 1.0 }
    low = -reach
    high = reach
  } else if low_seen {
    var top = high_value
    if let limits = spec.limits {
      if spec.max == null and limits.direction == "above" and high_value >= limits.elevated * 0.5 {
        top = if high_value > limits.elevated * 1.15 { high_value } else { limits.elevated * 1.15 }
      }
    }
    let pad = ((top - low_value) * 0.08)
    let adjusted_pad = if pad == 0.0 { 0.08 } else { pad }
    low = spec.min ?? (low_value - adjusted_pad)
    high = spec.max ?? (top + adjusted_pad)
  }
  if high <= low { high = low + 1.0 }
  let span_x = if spec.to_ms <= spec.from_ms { 1 } else { spec.to_ms - spec.from_ms }
  let stats_class = if has_data and spec.show_stats { " with-stats" } else { "" }
  let axis_class = if spec.time_axis { "" } else { " untimed" }
  var out: List[Str] = []
  var labels: List[Str] = []
  out += [f"<div class=\"chart{stats_class}\" data-chart=\"{html.escape(spec.key)}\" data-from=\"{spec.from_ms}\" data-to=\"{spec.to_ms}\" data-min-zoom=\"{spec.min_zoom_ms}\"><div class=\"chart-main\">"]
  out += [f"<div class=\"chart-plot{axis_class}\" data-chart-plot tabindex=\"0\" role=\"img\" aria-label=\"{html.escape(spec.aria)}\">"]
  out += [f"<svg class=\"chart-svg\" viewBox=\"0 0 {coord(PLOT_W)} {coord(PLOT_H)}\" preserveAspectRatio=\"none\" aria-hidden=\"true\">"]
  for tick in y_ticks(low, high, mirrored, spec.format) {
    out += [f"<line class=\"chart-grid\" x1=\"0\" y1=\"{coord(tick.y)}\" x2=\"{coord(PLOT_W)}\" y2=\"{coord(tick.y)}\"></line>"]
    labels += [f"<text class=\"chart-y-label\" x=\"-6\" y=\"{coord(tick.y + 3.0)}\" text-anchor=\"end\">{html.escape(tick.text)}</text>"]
  }
  if spec.time_axis { labels += [time_labels(spec.from_ms, spec.to_ms, 142)] }
  if let limits = spec.limits {
    var scored_columns: List[List[Float?]] = []
    for series in spec.series {
      if series.scored { scored_columns += [series.values] }
    }
    let evaluation = metrics.evaluate(spec.times, scored_columns, limits)
    for episode in evaluation.episodes {
      if spec.times.is_empty() { continue }
      let start_i = if episode.startIndex < 0 { 0 } else if episode.startIndex > spec.times.len() - 1 { spec.times.len() - 1 } else { episode.startIndex }
      let end_i = if episode.endIndex == null { spec.times.len() - 1 } else if (episode.endIndex ?? 0) > spec.times.len() - 1 { spec.times.len() - 1 } else { episode.endIndex ?? 0 }
      let x1 = chart_x(spec.times[start_i], spec.from_ms, spec.to_ms)
      let x2 = chart_x(spec.times[end_i], spec.from_ms, spec.to_ms)
      let width = x2 - x1
      if width > 0.0 {
        let note = html.escape(episode_title(episode, spec.times))
        out += [f"<rect class=\"chart-episode episode-{html.escape(episode.peak)}\" x=\"{coord(x1)}\" y=\"0\" width=\"{coord(width)}\" height=\"{coord(PLOT_H)}\"><title>{note}</title></rect>"]
      }
    }
    var levels: List[LimitLevel] = [LimitLevel(value: limits.critical, tone: "critical"), LimitLevel(value: limits.elevated, tone: "elevated")]
    var label_bottom = -1.0
    for item in levels {
      let y = chart_y(item.value, low, high)
      if y >= 0.0 and y <= PLOT_H {
        out += [f"<line class=\"chart-limit limit-{item.tone}\" x1=\"0\" y1=\"{coord(y)}\" x2=\"{coord(PLOT_W)}\" y2=\"{coord(y)}\"></line>"]
        if y >= label_bottom {
          labels += [f"<text class=\"chart-limit-label\" x=\"100%\" dx=\"-4\" y=\"{coord(y + 11.0)}\" text-anchor=\"end\">{html.escape(format_value(spec.format, item.value))}</text>"]
          label_bottom = y + 11.0
        }
      }
    }
  }
  var event_labels: List[EventLabel] = []
  for event in spec.events |> sort-by { |item| item.atMs } {
    if event.atMs < spec.from_ms or event.atMs > spec.to_ms { continue }
    let x = chart_x(event.atMs, spec.from_ms, spec.to_ms)
    out += [f"<line class=\"chart-event\" x1=\"{coord(x)}\" y1=\"0\" x2=\"{coord(x)}\" y2=\"{coord(PLOT_H)}\"></line>"]
    if !event_labels.is_empty() and x - event_labels[-1].x < 100.0 and event_labels[-1].text == event.label {
      event_labels[event_labels.len() - 1] = EventLabel(x: event_labels[-1].x, text: event.label, count: event_labels[-1].count + 1)
    } else { event_labels += [EventLabel(x:, text: event.label, count: 1)] }
  }
  for item in event_labels {
    let text = if item.count == 1 { item.text } else { f"{item.count} {item.text}s" }
    let side = if item.x > 800.0 { "dx=\"-3\" text-anchor=\"end\"" } else { "dx=\"3\"" }
    labels += [f"<text class=\"chart-event-label\" x=\"{coord(item.x / PLOT_W * 100.0)}%\" y=\"11\" {side}>{html.escape(text)}</text>"]
  }
  let xs = [coord(chart_x(time, spec.from_ms, spec.to_ms)) for time in spec.times]
  for idx in range(spec.series.len()) {
    let series = spec.series[idx]
    let fill_area = spec.area and (idx == 0 or series.mirror)
    let shapes = series_path(xs, series.values, low, high, series.mirror, series.join_gaps, fill_area)
    if fill_area and shapes.area != "" {
      out += [f"<path class=\"chart-area viz-{html.escape(series.color)}\" d=\"{html.escape(shapes.area)}\"></path>"]
    }
    if shapes.path != "" {
      let dashed = if series.dashed { " dashed" } else { "" }
      out += [f"<path class=\"chart-line viz-{html.escape(series.color)}{dashed}\" d=\"{html.escape(shapes.path)}\"></path>"]
    }
    if shapes.points != "" {
      out += [f"<path class=\"chart-point viz-{html.escape(series.color)}\" d=\"{html.escape(shapes.points)}\"></path>"]
    }
  }
  out += [f"<line class=\"chart-crosshair\" x1=\"0\" y1=\"0\" x2=\"0\" y2=\"{coord(PLOT_H)}\"></line>"]
  out += [f"<rect class=\"chart-zoom\" x=\"0\" y=\"0\" width=\"0\" height=\"{coord(PLOT_H)}\"></rect>"]
  out += [f"</svg><svg class=\"chart-labels\" aria-hidden=\"true\">{labels.join("")}</svg>"]
  if !has_data {
    out += ["<div class=\"chart-empty\">No samples in this range.</div>"]
  }
  out += ["<div class=\"chart-tip\" hidden></div>"]
  out += ["</div>"]
  if has_data and !spec.show_stats {
    out += ["<div class=\"chart-legend-inline\">"]
    for series in spec.series {
      let latest = metrics.last_value(series.values)
      let health = if series.scored { format.health_of(latest, spec.limits) } else { null }
      let dashed = if series.dashed { " dashed" } else { "" }
      let mark = if series.scored { health_mark_html(health) } else { "" }
      out += [f"<span class=\"inline-key\"><span class=\"legend-swatch viz-{html.escape(series.color)}{dashed}\"></span><span>{html.escape(series.label)}</span><b>{format_value(spec.format, latest)}</b>{mark}</span>"]
    }
    out += ["</div>"]
  }
  out += ["</div>"]
  if has_data and spec.show_stats {
    out += [f"<table class=\"chart-stats\" aria-label=\"{html.escape(spec.label)} series statistics\">"]
    out += ["<thead><tr><th scope=\"col\"><span class=\"sr-only\">Series</span></th><th scope=\"col\">Series</th><th scope=\"col\">Min</th><th scope=\"col\">Avg</th><th scope=\"col\">Max</th><th scope=\"col\">Last</th></tr></thead><tbody>"]
    for series in spec.series {
      let stats = metrics.window_stats(series.values, 0, series.values.len() - 1)
      let dashed = if series.dashed { " dashed" } else { "" }
      let min_text = if let found = stats { format_value(spec.format, found.min) } else { format.ONE }
      let avg_text = if let found = stats { format_value(spec.format, found.avg) } else { format.ONE }
      let max_text = if let found = stats { format_value(spec.format, found.max) } else { format.ONE }
      let mark = if series.scored { health_mark_html(format.health_of(metrics.last_value(series.values), spec.limits)) } else { "" }
      let last_text = if let found = stats { format_value(spec.format, found.last) } else { format.ONE }
      out += [f"<tr><td><span class=\"legend-swatch viz-{html.escape(series.color)}{dashed}\"></span></td><td>{html.escape(series.label)}{mark}</td><td>{min_text}</td><td>{avg_text}</td><td>{max_text}</td><td>{last_text}</td></tr>"]
    }
    out += ["</tbody></table>"]
  }
  out += ["<details class=\"chart-data\"><summary>Data table</summary><div class=\"table-scroll\">"]
  out += [f"<table class=\"data-table compact\" data-chart-table data-span=\"{span_x}\" aria-label=\"{html.escape(spec.label)} data\">"]
  out += ["<thead><tr><th scope=\"col\">Time</th>"]
  for series in spec.series {
    out += [f"<th scope=\"col\">{html.escape(series.label)}</th>"]
  }
  out += ["</tr></thead><tbody>"]
  for row in range(spec.times.len()) {
    let time = spec.times[row]
    out += [f"<tr data-at=\"{time}\"><th scope=\"row\">{format.axis_time(time, span_x)}</th>"]
    for series in spec.series {
      if let value = series.values[row] {
        out += [f"<td>{format_value(spec.format, value)}</td>"]
      } else {
        out += ["<td data-null=\"true\">—</td>"]
      }
    }
    out += ["</tr>"]
  }
  out += ["</tbody></table></div></details>"]
  out += ["</div>"]
  out.join("\n")
}

## Render a sparkline SVG.
export pure render_sparkline(spec: SparkSpec) -> Str {
  var count = 0
  for track in spec.tracks {
    if track.values.len() > count { count = track.values.len() }
  }
  if count <= 80 { return render_sparkline_core(spec) }
  let stride = (count + 79) / 80
  var sampled_tracks: List[SparkTrack] = []
  for track in spec.tracks {
    var out: List[Float?] = []
    var start = 0
    let length = track.values.len()
    while start < length {
      let end = if start + stride > length { length } else { start + stride }
      let first_raw = track.values[start]
      if first_raw == null {
        out += [null]
        start = end
        continue
      }
      let first_value = first_raw ?? 0.0
      var best = first_value
      var best_abs = first_value.abs()
      var all_present = true
      for i in range(start + 1, end) {
        let raw = track.values[i]
        if raw == null { all_present = false; break }
        let value = raw ?? 0.0
        let magnitude = value.abs()
        if magnitude > best_abs { best = value; best_abs = magnitude }
      }
      out += [if all_present { best } else { null }]
      start = end
    }
    sampled_tracks += [SparkTrack(values: out, class: track.class, mirror: track.mirror)]
  }
  var sampled_times: List[Int]? = spec.times
  if spec.times != null {
    let ts = spec.times ?? []
    var times_out: List[Int] = []
    var start = 0
    while start < ts.len() {
      let end = if start + stride > ts.len() { ts.len() } else { start + stride }
      times_out += [ts[end - 1]]
      start = end
    }
    sampled_times = times_out
  }
  render_sparkline_core(SparkSpec(label: spec.label, tracks: sampled_tracks, times: sampled_times, window: spec.window, zero_based: spec.zero_based, low: spec.low, high: spec.high, limits: spec.limits, health: spec.health, extra_class: spec.extra_class))
}

pure render_sparkline_core(spec: SparkSpec) -> Str {
  var count = 0
  for track in spec.tracks {
    if track.values.len() > count { count = track.values.len() }
  }
  let extra = if spec.extra_class == "" { "" } else { " " + spec.extra_class }
  let health_class = if spec.health == null or spec.health == "ok" { "" } else { " health-" + (spec.health ?? "ok") }
  let aria = html.escape(spec.label)
  if count == 0 {
    return f"<svg class=\"sparkline{health_class}{extra}\" viewBox=\"0 0 160 40\" role=\"img\" aria-label=\"{aria}\" preserveAspectRatio=\"none\"></svg>"
  }
  let from_value = if spec.window != null { (spec.window ?? metrics.Zoom(fromMs: 0, toMs: 0)).fromMs } else if spec.times != null and !(spec.times ?? []).is_empty() { (spec.times ?? [])[0] } else { null }
  let to_value = if spec.window != null { (spec.window ?? metrics.Zoom(fromMs: 0, toMs: 0)).toMs } else if spec.times != null and !(spec.times ?? []).is_empty() { (spec.times ?? [])[-1] } else { null }
  let timed = spec.times != null and from_value != null and to_value != null and (to_value ?? 0) > (from_value ?? 0)
  let mirrored = spec.tracks |> any { .mirror }
  var xs: List[Float?] = []
  if timed {
    let times = spec.times ?? []
    let start = from_value ?? 0
    let finish = to_value ?? 1
    let span_x = (finish - start).float()
    for i in range(count) {
      if i >= times.len() {
        xs += [null]
        continue
      }
      let frac = (times[i] - start).float() / span_x
      xs += [if frac < 0.0 { 0.0 } else if frac > 1.0 { SPARK_W.float() } else { frac * SPARK_W.float() }]
    }
  } else {
    let denom = if count <= 1 { 1.0 } else { (count - 1).float() }
    for i in range(count) {
      xs += [if count <= 1 { 0.0 } else { i.float() / denom * SPARK_W.float() }]
    }
  }
  var present_first: Float? = null
  var present_last: Float? = null
  var seen_value = false
  var min_value = 0.0
  var max_value = 0.0
  for track in spec.tracks {
    for i in range(track.values.len()) {
      if let raw = track.values[i] {
        guard let point_x = xs[i] else { continue }
        if present_first == null or point_x < (present_first ?? point_x) { present_first = point_x }
        if present_last == null or point_x > (present_last ?? point_x) { present_last = point_x }
        let drawn = if track.mirror { -raw } else { raw }
        if !seen_value {
          min_value = drawn
          max_value = drawn
          seen_value = true
        } else {
          if drawn < min_value { min_value = drawn }
          if drawn > max_value { max_value = drawn }
        }
      }
    }
  }
  var low = if spec.low != null { spec.low ?? min_value } else if mirrored or spec.zero_based { if min_value < 0.0 { min_value } else { 0.0 } } else { min_value }
  var high = if spec.high != null { spec.high ?? max_value } else if mirrored { if max_value > 0.0 { max_value } else { 0.0 } } else { max_value }
  if !seen_value { low = 0.0; high = 1.0 }
  if high <= low { high = low + 1.0 }
  let span = high - low
  let baseline_y = if mirrored { 36.0 - ((0.0 - low) / span) * 30.0 } else { 40.0 }
  let baseline_text = coord(baseline_y)
  var out: List[Str] = []
  out += [f"<svg class=\"sparkline{health_class}{extra}\" viewBox=\"0 0 160 40\" role=\"img\" aria-label=\"{aria}\" preserveAspectRatio=\"none\">"]
  if !seen_value {
    out += ["<rect class=\"spark-gap\" x=\"0\" y=\"0\" width=\"160\" height=\"40\"></rect>"]
  } else {
    if (present_first ?? 0.0) > 0.5 {
      out += [f"<rect class=\"spark-gap\" x=\"0\" y=\"0\" width=\"{coord(present_first ?? 0.0)}\" height=\"40\"></rect>"]
    }
    if (present_last ?? SPARK_W.float()) < SPARK_W.float() - 0.5 {
      let start_x = present_last ?? 0.0
      let width = SPARK_W.float() - start_x
      out += [f"<rect class=\"spark-gap\" x=\"{coord(start_x)}\" y=\"0\" width=\"{coord(width)}\" height=\"40\"></rect>"]
    }
  }
  var track_paths: List[Str] = []
  var track_areas: List[Str] = []
  var dot_x: Float? = null
  var dot_x_text = ""
  var dot_y_text = ""
  for t_index in range(spec.tracks.len()) {
    let track = spec.tracks[t_index]
    let make_area = t_index == 0 or track.mirror
    var line_segments: List[Str] = []
    var area_segments: List[Str] = []
    var line_parts: List[Str] = []
    var area_parts: List[Str] = []
    var segment_last_x = ""
    for i in range(track.values.len()) {
      if let raw = track.values[i] {
        guard let point_x = xs[i] else { continue }
        let drawn = if track.mirror { -raw } else { raw }
        let point_y = 36.0 - ((drawn - low) / span) * 30.0
        let x_text = coord(point_x)
        let point = x_text + "," + coord(point_y)
        if line_parts.is_empty() {
          line_parts += ["M" + point]
          if make_area {
            area_parts += ["M" + x_text + "," + baseline_text, "L" + point]
          }
        } else {
          line_parts += ["L" + point]
          if make_area { area_parts += ["L" + point] }
        }
        if make_area { segment_last_x = x_text }
        if t_index == 0 and (dot_x == null or point_x >= (dot_x ?? point_x)) {
          dot_x = point_x
          dot_x_text = x_text
          dot_y_text = coord(point_y)
        }
      } else if !line_parts.is_empty() {
        line_segments += [line_parts.join(" ")]
        line_parts = []
        if make_area {
          area_parts += ["L" + segment_last_x + "," + baseline_text + " Z"]
          area_segments += [area_parts.join(" ")]
          area_parts = []
        }
      }
    }
    if !line_parts.is_empty() {
      line_segments += [line_parts.join(" ")]
      if make_area {
        area_parts += ["L" + segment_last_x + "," + baseline_text + " Z"]
        area_segments += [area_parts.join(" ")]
      }
    }
    track_paths += [line_segments.join(" ")]
    track_areas += [area_segments.join(" ")]
  }
  for t_index in range(spec.tracks.len()) {
    if track_areas[t_index] != "" {
      let track_class = if spec.tracks[t_index].class == "" { "" } else { " " + spec.tracks[t_index].class }
      out += [f"<path class=\"spark-area{track_class}\" d=\"{html.escape(track_areas[t_index])}\"></path>"]
    }
  }
  for t_index in range(spec.tracks.len()) {
    if track_paths[t_index] != "" {
      let track_class = if spec.tracks[t_index].class == "" { "" } else { " " + spec.tracks[t_index].class }
      out += [f"<path class=\"spark-line{track_class}\" d=\"{html.escape(track_paths[t_index])}\"></path>"]
    }
  }
  if dot_x != null {
    out += [f"<circle class=\"spark-dot\" cx=\"{dot_x_text}\" cy=\"{dot_y_text}\" r=\"2.2\"></circle>"]
  }
  out += ["</svg>"]
  out.join("")
}
