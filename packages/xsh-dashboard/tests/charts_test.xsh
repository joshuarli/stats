##! Chart axes, lone samples, event labels and browser-local time hooks.
use charts
use metrics

const HOUR_MS = 3600000
const START_MS = 1793829600000

pure chart(values: List[Float?], kind: charts.Format, events: List[charts.ChartEvent] = [], show_stats: Bool = false) -> Str {
  let times = [START_MS + index * 60000 for index in range(values.len())]
  let series = charts.RawSeries(label: "probe", color: "blue", track: metrics.Track(times:, values:), scored: false, dashed: false, mirror: false, join_gaps: false)
  charts.render_chart(charts.build_chart("probe", "probe", [series], 60000, kind, null, 0.0, null, false, true, show_stats, events, null, START_MS, START_MS + HOUR_MS, 60000))
}

test y_axis_uses_round_values_in_the_units_it_prints {
  let counts = chart([0.0, 14.5], .Count)
  for text in [">0</text>", ">5</text>", ">10</text>", ">15</text>"] { assert text in counts, text }
  let sizes = chart([0.0, 60.0 * 1073741824.0], .ByteSize)
  for text in [">0 B</text>", ">20 GiB</text>", ">40 GiB</text>", ">60 GiB</text>"] { assert text in sizes, text }
}

test time_axis_marks_whole_steps_the_browser_can_rewrite {
  let html = chart([1.0, 2.0], .Count)
  assert f"data-ms=\"{START_MS}\" data-span=\"{HOUR_MS}\"" in html
  assert f"data-ms=\"{START_MS + 600000}\" data-span=\"{HOUR_MS}\"" in html
  assert html.split("class=\"chart-x-label").len() == 8
}

test a_sample_between_gaps_is_drawn_as_a_point {
  let lone = chart([1.0, null, null], .Count)
  assert "class=\"chart-point viz-blue\"" in lone
  assert "class=\"chart-line" not in lone
  let joined = chart([1.0, 2.0, 1.0], .Count)
  assert "class=\"chart-line viz-blue\"" in joined
  assert "class=\"chart-point" not in joined
}

test neighbouring_events_share_one_counted_label {
  let near = [charts.ChartEvent(atMs: START_MS + 3000000, label: "reboot"), charts.ChartEvent(atMs: START_MS + 3060000, label: "reboot")]
  let html = chart([1.0, 2.0], .Count, events: near)
  assert ">2 reboots</text>" in html
  assert html.split("class=\"chart-event\"").len() == 3
  let far = [charts.ChartEvent(atMs: START_MS, label: "reboot"), charts.ChartEvent(atMs: START_MS + 3000000, label: "reboot")]
  assert chart([1.0, 2.0], .Count, events: far).split(">reboot</text>").len() == 3
}

test statistics_replace_the_inline_legend {
  let html = chart([1.0, 2.0], .Count, show_stats: true)
  assert "class=\"chart-stats\"" in html
  assert "chart-legend-inline" not in html
}
