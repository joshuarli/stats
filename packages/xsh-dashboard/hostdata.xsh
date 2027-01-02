##! Host-level metrics assembled from decoded history bundles.
use format
use history_decode
use metrics
use model

type Usage = {track: metrics.Track, now: Float?}
type FsEntry = {mount: Str, total: Float, used: Float, used_percent: Float}

## One host's fleet metrics.
export type Machine = {id: Str, name: Str, fromMs: Int, toMs: Int, stepMs: Int, cores: Float?, memoryBytes: Float?, cpu: Usage, cpuPercent: Float?, gpuPercent: Usage, memory: Usage, load: Usage, read: Usage, write: Usage, received: Usage, sent: Usage, diskTotal: Float?, diskUsed: Float?, fullestMount: Str?, fullestPercent: Float?}
## Per-column maxima shared by fleet rows.
export type FleetScale = {cores: Float, memory: Float, load: Float, disk: Float, read: Float, write: Float, received: Float, sent: Float}

pure cells_of(table: history_decode.Table, name: Str) -> List[Float?] {
  metrics.cells(table, name)
}

pure empty_history(kind: Str) -> history_decode.History {
  history_decode.History(kind:, range: null, fromMs: 0, toMs: 0, resolution: "raw", stepMs: 15000, table: history_decode.empty_table(), series: [])
}

## Read one history family from a decoded bundle, or an empty family when absent.
export pure family_of(bundle: history_decode.Bundle, kind: Str) -> history_decode.History {
  if kind in bundle.histories {
    bundle.histories.get(kind) ?? empty_history(kind)
  } else { empty_history(kind) }
}

pure series_tracks(family: history_decode.History, field: Str) -> List[metrics.Track] {
  var tracks: List[metrics.Track] = []
  for series in family.series {
    tracks += [metrics.Track(times: series.table.times, values: cells_of(series.table, field))]
  }
  tracks
}

pure usage_of(tracks: List[metrics.Track], step_ms: Int) -> Usage {
  let aligned = metrics.align_tracks(tracks, step_ms)
  let values = if aligned.columns.is_empty() { [] } else { aligned.columns[0] }
  Usage(track: metrics.Track(times: aligned.times, values:), now: metrics.last_cell(values))
}

pure scaled_cpu(history: history_decode.History, cores: Float?) -> List[Float?] {
  let used = metrics.cpu_used(history.table)
  var out: List[Float?] = []
  for value in used {
    if let percent = value {
      if let count = cores { out += [percent / 100.0 * count] } else { out += [null] }
    } else { out += [null] }
  }
  out
}

## Build fleet metrics for one host and its histories.
export pure machine(host: model.Host, bundle: history_decode.Bundle) -> Machine {
  let summary = family_of(bundle, "summary")
  let disks = family_of(bundle, "disks")
  let nets = family_of(bundle, "nets")
  let filesystems = family_of(bundle, "filesystems")
  let table = summary.table
  let step = summary.stepMs
  let cores = metrics.last_value(cells_of(table, "cpuCount"))
  let cpu_track_value = scaled_cpu(summary, cores)
  let cpu_usage = usage_of([metrics.Track(times: table.times, values: cpu_track_value)], step)
  let gpu_usage = usage_of([metrics.Track(times: table.times, values: cells_of(table, "gpu.busyPct"))], step)
  let memory_usage = usage_of([metrics.Track(times: table.times, values: metrics.memory_used_bytes(table))], step)
  let load_usage = usage_of([metrics.Track(times: table.times, values: cells_of(table, "load.one"))], step)
  let read_usage = usage_of(series_tracks(disks, "readBytesPerSec"), disks.stepMs)
  let write_usage = usage_of(series_tracks(disks, "writeBytesPerSec"), disks.stepMs)
  let recv_usage = usage_of(series_tracks(nets, "rxBytesPerSec"), nets.stepMs)
  let sent_usage = usage_of(series_tracks(nets, "txBytesPerSec"), nets.stepMs)
  var entries: List[FsEntry] = []
  for series in filesystems.series {
    let total = metrics.last_value(cells_of(series.table, "total"))
    let available = metrics.last_value(cells_of(series.table, "available"))
    let share = metrics.last_value(metrics.used_share(series.table))
    if total != null and available != null and share != null {
      let whole = total ?? 0.0
      let free = available ?? 0.0
      let used = if whole - free > 0.0 { whole - free } else { 0.0 }
      let mount = series.name ?? series.id
      entries += [FsEntry(mount:, total: whole, used:, used_percent: share ?? 0.0)]
    }
  }
  var disk_total: Float? = null
  var disk_used: Float? = null
  var fullest_mount: Str? = null
  var fullest_percent: Float? = null
  for entry in entries {
    disk_total = (disk_total ?? 0.0) + entry.total
    disk_used = (disk_used ?? 0.0) + entry.used
    if fullest_percent == null or entry.used_percent > (fullest_percent ?? entry.used_percent) {
      fullest_percent = entry.used_percent
      fullest_mount = entry.mount
    }
  }
  Machine(id: host.hostId, name: host.name, fromMs: summary.fromMs, toMs: summary.toMs, stepMs: step, cores:, memoryBytes: metrics.last_value(cells_of(table, "mem.total")), cpu: cpu_usage, cpuPercent: metrics.last_cell(metrics.cpu_used(table)), gpuPercent: gpu_usage, memory: memory_usage, load: load_usage, read: read_usage, write: write_usage, received: recv_usage, sent: sent_usage, diskTotal: disk_total, diskUsed: disk_used, fullestMount: fullest_mount, fullestPercent: fullest_percent)
}

pure max_of(values: List[Float?], initial: Float) -> Float {
  var high = initial
  for value in values {
    if let found = value {
      if found > high { high = found }
    }
  }
  high
}

## Shared scale for fleet rows.
export pure fleet_scale(machines: List[Machine]) -> FleetScale {
  var cores = 1.0
  var memory = 1.0
  var load = 1.0
  var disk = 1.0
  var read = 1.0
  var write = 1.0
  var received = 1.0
  var sent = 1.0
  for entry in machines {
    if let value = entry.cores { if value > cores { cores = value } }
    if let value = entry.memoryBytes { if value > memory { memory = value } }
    if let value = entry.diskTotal { if value > disk { disk = value } }
    load = max_of(entry.load.track.values, load)
    read = max_of(entry.read.track.values, read)
    write = max_of(entry.write.track.values, write)
    received = max_of(entry.received.track.values, received)
    sent = max_of(entry.sent.track.values, sent)
  }
  FleetScale(cores:, memory:, load:, disk:, read:, write:, received:, sent:)
}

## Figure a sortable fleet column compares.
export pure headline(entry: Machine, key: Str) -> Float? {
  match key {
    "cpu" => entry.cpu.now
    "gpu" => entry.gpuPercent.now
    "memory" => entry.memory.now
    "load" => entry.load.now
    "diskSpace" => if entry.diskTotal != null and entry.diskUsed != null { (entry.diskTotal ?? 0.0) - (entry.diskUsed ?? 0.0) } else { null }
    "diskIO" => entry.read.now
    "network" => entry.received.now
    "size" => entry.cores
    else => null
  }
}

## Total of historical tracks over one step, used by the fleet strip.
export pure fleet_track(tracks: List[metrics.Track], step_ms: Int) -> metrics.Track {
  if tracks.is_empty() { return metrics.Track(times: [], values: []) }
  var host_times: List[Int] = []
  var seen: Map[Bool] = {}
  var buckets: List[Map[Float]] = []
  var counts: List[Map[Float]] = []
  var firsts: List[Int?] = []
  for track in tracks {
    var sums: Map[Float] = {}
    var nums: Map[Float] = {}
    var first_at: Int? = null
    for i in range(track.times.len()) {
      if let value = track.values[i] {
        let at = (track.times[i] / step_ms) * step_ms
        let key = f"{at}"
        if first_at == null or at < (first_at ?? at) { first_at = at }
        sums[key] = (sums.get(key) ?? 0.0) + value
        nums[key] = (nums.get(key) ?? 0.0) + 1.0
        if key not in seen {
          seen[key] = true
          host_times += [at]
        }
      }
    }
    buckets += [sums]
    counts += [nums]
    firsts += [first_at]
  }
  let ordered = host_times |> unique-by . |> sort()
  var times: List[Int] = []
  if ordered.len() >= 2 {
    var at = ordered[0] + step_ms
    while at < ordered[ordered.len() - 1] {
      times += [at]
      at = at + step_ms
    }
  }
  var values: List[Float?] = []
  for at in times {
    var total: Float? = null
    var missing = false
    for h in range(tracks.len()) {
      let first_at = firsts[h]
      if first_at != null and (first_at ?? at) > at { continue }
      let key = f"{at}"
      if key not in buckets[h] {
        missing = true
        break
      }
      let sum = buckets[h].get(key) ?? 0.0
      let num = counts[h].get(key) ?? 1.0
      total = (total ?? 0.0) + sum / num
    }
    if missing { values += [null] } else { values += [total] }
  }
  metrics.Track(times:, values:)
}
