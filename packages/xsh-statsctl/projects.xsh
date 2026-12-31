##! Decode project discovery and render the reference CLI's rows.
use display
type Probe = {name: Str, url: Str}
type Collector = {lastRunAtMs: Int?, lastSuccessAtMs: Int?, lastError: Str?, stale: Bool}
type Project = {
  id: Str, name: Str, worker: Str, workerBilling: Str, buckets: List[Str],
  durableObjectNamespaces: List[Str], d1Databases: List[Str], probes: List[Probe], collector: Collector,
}

pure valid(items: List[Project]) -> Bool {
  if items.len() > 256 { return false }
  var seen: List[Str] = []
  for item in items {
    if item.id in seen or display.width(item.id) > 32 or display.width(item.name) > 128 or display.width(item.worker) > 63 { return false }
    seen = seen.push(item.id)
    if !(item.workerBilling in ["requests-and-cpu", "cpu-only"]) or item.probes.len() > 64 { return false }
    for probe in item.probes {
      if display.width(probe.name) > 128 or display.width(probe.url) > 2048 { return false }
    }
    for group in [item.buckets, item.durableObjectNamespaces, item.d1Databases] {
      if group.len() > 256 { return false }
      for value in group {
        if display.width(value) > 256 { return false }
      }
    }
    let state = item.collector
    if display.width(state.lastError ?? "") > 1024 { return false }
    for stamp in [state.lastRunAtMs, state.lastSuccessAtMs] {
      if let ms = stamp {
        if ms < 0 or ms > 9007199254740991 { return false }
      }
    }
  }
  true
}

## Reject incomplete collector state before rendering any project.
export proc render(data: Any, machine: Bool) -> Result[Map[Any], Error] {
  let items = data.require(List[Project])?
  fail "invalid project list" if !valid(items)
  # XSH treats absent optional fields as null. The HTTP contract requires each key.
  for row in data.require(List[Map[Any]])? {
    let state = row.get("collector")?.require(Map[Any])?
    for key in ["lastError", "lastRunAtMs", "lastSuccessAtMs"] {
      fail "missing collector field" if !(key in state)
    }
  }
  let ordered = items |> sort-by .id |> collect()
  if !machine {
    if items.is_empty() {
      print "no projects configured"
    } else {
      var rows = [["project", "worker", "collector", "last success"]]
      for item in ordered {
        let state = item.collector
        rows = rows.push([item.id, item.worker, if state.stale { "stale" } else { "fresh" }, display.timestamp(state.lastSuccessAtMs)?])
      }
      display.table(rows)?
    }
  }
  Ok({projects: ordered})
}
