use history_data
use history_frame
use history_series

test device_families_use_the_longest_series_for_downsampling {
  let first = history_data.Point(id: "8:1", name: "sda1", at_ms: 0, values: [null])
  let other = history_data.Point(id: "8:2", name: "sda2", at_ms: 0, values: [1.23456])
  let rows = [other, {...other, at_ms: 1}, @[{
    ...first, name: if i == 901 { "data" } else { "sda1" }, at_ms: i,
  } for i in range(902)]]
  let result = history_series.project(rows, ["value"], 15000)?
  assert result.step_ms == 30000 and result.series.len() == 2
  assert result.series[0].id == "8:1" and result.series[0].name == "data"
  assert result.series[0].columns.len() == 1
  let timestamps: List[Float?] = [(2 * i).float() for i in range(451)]
  assert result.series[0].columns[0].values == timestamps
  assert result.series[1].columns == [history_frame.Column("atMs", false, [0.0]), history_frame.Column("value", false, [1.235])]
}

test device_columns_preserve_gaps_and_reject_mismatched_widths {
  let first = history_data.Point(id: "a", name: null, at_ms: 1000, values: [0.0, null])
  let values: List[Float?] = [null, 1.0]
  let next = {...first, at_ms: 3000, values: values}
  let result = history_series.project([first, next], ["x", "y"], 1000)?
  assert result.step_ms == 1000
  assert result.series[0].columns == [
    history_frame.Column("atMs", false, [1000.0, 3000.0]),
    history_frame.Column("x", false, first.values),
    history_frame.Column("y", false, values),
  ]
  assert history_series.project([first], ["x"], 1000) is Err(_)
  assert history_series.project([], ["x"], 1000)? == history_frame.Group(1000, [])
}
