use history_frame
use history_window

const HOST = "h_0123456789abcdef0123456789abcdef"
const START = 1000
const END = 9000

type Fleet = {disks: history_frame.Group, nets: history_frame.Group, filesystems: history_frame.Group}
type Input = {columns: List[history_frame.Column], fleet: Fleet?}

proc reference(input: Input) -> Result[Str, Error] {
  let source = r"""
import { encodeHostBundle, encodeHostHistory, hostHistoryColumns } from './cloudflare/src/history-frame.ts';
const input = JSON.parse(process.argv[1]);
const hostId = 'h_0123456789abcdef0123456789abcdef';
const common = {hostId, range: '1h', fromMs: 1000, toMs: 9000, resolution: 'raw'};
function points(columns) {
  const rows = columns[0]?.values.length ?? 0;
  return Array.from({length: rows}, (_, i) => {
    const p = {};
    for (const col of columns) if (col.values[i] !== null) p[col.name] = col.name === 'partial' ? !!col.values[i] : col.values[i];
    return p;
  });
}
const summary = hostHistoryColumns({...common, kind: 'summary', stepMs: 1000, points: points(input.columns)});
if (input.fleet === null) {
  process.stdout.write(Buffer.from(encodeHostHistory(summary)).toString('hex'));
} else {
  const histories = ['disks', 'nets', 'filesystems'].map(kind => {
    const group = input.fleet[kind];
    const series = group.series.map(entry => ({id: entry.id, ...(entry.name === null ? {} : {name: entry.name}), points: points(entry.columns)}));
    return hostHistoryColumns({...common, kind, stepMs: group.step_ms, series});
  });
  process.stdout.write(Buffer.from(encodeHostBundle(hostId, [summary, ...histories])).toString('hex'));
}
"""
  let data = json.encode(input)?
  run.text node --input-type=module -e $source $data
}

pure col(name: Str, values: List[Float?], is_byte = false) -> history_frame.Column {
  history_frame.Column(name:, is_byte:, values:)
}

pure frame(input: Input) -> Result[Bytes, Error] {
  let window = history_window.Window(range: .Hour, from_ms: START, to_ms: END, resolution: .Raw)
  let points = history_frame.Series(id: "", name: null, columns: input.columns)
  let summary = history_frame.Family(.Summary, history_frame.Group(1000, [points]))
  let content: history_frame.Content = if let fleet = input.fleet {
    .Bundle([summary, history_frame.Family(.Disks, fleet.disks), history_frame.Family(.Nets, fleet.nets), history_frame.Family(.Filesystems, fleet.filesystems)], null)
  } else { .Single(summary) }
  history_frame.encode(HOST, window, content)
}

proc compare(input: Input) {
  let expected = reference(input)?
  let actual = frame(input)?
  assert actual.hex() == expected
}

test sparse_bundle_matches_node_with_shared_and_distinct_axes {
  let axis: List[Float?] = [1000.0, 2000.0, 3000.0, 4000.0, 5000.0, 6000.0, 7000.0, 8000.0, 9000.0]
  let different: List[Float?] = [1000.0, 2000.0, 3000.0, 4000.0, 5000.0, 6000.0, 7000.0, 8000.0, 8999.0]
  let sparse: List[Float?] = [1.0, null, 3.0, null, 5.0, 6.0, null, 8.0, 9.0]
  let missing: List[Float?] = [null, null, null, null, null, null, null, null, null]
  let partial: List[Float?] = [1.0, 0.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0.0, 1.0]
  let columns = [col("atMs", axis), col("coverageMs", sparse), col("partial", partial, is_byte: true), col("cpuCount", missing)]
  let disks = history_frame.Group(2000, [
    history_frame.Series(id: "sda", name: "disk \"one\"", columns: [col("atMs", axis), col("readBytesPerSec", sparse), col("writeBytesPerSec", missing)]),
    history_frame.Series(id: "sdb", name: null, columns: [col("atMs", different), col("readBytesPerSec", sparse)])
  ])
  let nets = history_frame.Group(3000, [history_frame.Series(id: "eth0", name: null, columns: [col("atMs", axis), col("rxBytesPerSec", sparse), col("txBytesPerSec", missing)])])
  let filesystems = history_frame.Group(4000, [history_frame.Series(id: "/", name: "root", columns: [col("atMs", different), col("total", sparse), col("available", missing)])])
  compare(Input(columns:, fleet: Fleet(disks:, nets:, filesystems:)))
}

test empty_families_and_empty_series_match_node {
  let columns: List[history_frame.Column] = []
  let empty = history_frame.Group(1000, [])
  let single = history_frame.Group(1000, [history_frame.Series(id: "empty", name: null, columns:)])
  compare(Input(columns:, fleet: Fleet(disks: empty, nets: single, filesystems: empty)))
}

test shared_axes_match_node_when_absent_slots_have_zero_values {
  let columns = [col("atMs", [null, 0.0, 2000.0]), col("partial", [0.0, 0.0, 0.0], is_byte: true)]
  let disks = history_frame.Group(1000, [history_frame.Series(id: "sda", name: null, columns: [col("atMs", [0.0, null, 2000.0]), col("readBytesPerSec", [1.0, 2.0, 3.0])])])
  let empty = history_frame.Group(1000, [])
  compare(Input(columns:, fleet: Fleet(disks:, nets: empty, filesystems: empty)))
}

test ordinary_summary_bytes_remain_unchanged {
  let columns = [col("atMs", [1000.0, 2000.0]), col("coverageMs", [1000.0, null]), col("partial", [0.0, 1.0], is_byte: true)]
  compare(Input(columns:, fleet: null))
}

test bundle_rejects_mismatched_column_lengths {
  let empty = history_frame.Group(1000, [])
  let bad = [col("atMs", [1000.0, 2000.0]), col("coverageMs", [1000.0])]
  let fleet = Fleet(disks: empty, nets: empty, filesystems: empty)
  assert frame(Input(columns: bad, fleet:)) is Err(_)
}
