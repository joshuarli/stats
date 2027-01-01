##! Decode project discovery and render the reference CLI's rows.
use display
type Probe = {name: Str, url: Str}
type Collector = {lastRunAtMs: Int?, lastSuccessAtMs: Int?, lastError: Str?, stale: Bool}
type Project = {
  id: Str, name: Str, worker: Str, workerBilling: Str, buckets: List[Str],
  durableObjectNamespaces: List[Str], d1Databases: List[Str], probes: List[Probe], collector: Collector,
}

proc project_timestamp(ms: Int?) -> Result[Str, Error] {
  let text = display.timestamp(ms)?
  if text.starts_with("+") and text.split("-")[0].byte_len() == 6 {
    return "+0" + text[1..]
  }
  text
}

pure valid(items: List[Project]) -> Bool {
  return false when items.len() > 256
  var seen = []
  for item in items {
    if item.id in seen or display.width(item.id) > 32 or display.width(item.name) > 128 or display.width(item.worker) > 63 { return false }
    seen += [item.id]
    if !(item.workerBilling in ["requests-and-cpu", "cpu-only"]) or item.probes.len() > 64 { return false }
    for probe in item.probes {
      return false when display.width(probe.name) > 128 or display.width(probe.url) > 2048
    }
    for group in [item.buckets, item.durableObjectNamespaces, item.d1Databases] {
      return false when group.len() > 256
      for value in group {
        return false when display.width(value) > 256
      }
    }
    let state = item.collector
    return false when display.width(state.lastError ?? "") > 1024
    for stamp in [state.lastRunAtMs, state.lastSuccessAtMs] {
      if let ms = stamp {
        return false when ms < 0 or ms > 9007199254740991
      }
    }
  }
  true
}

## Reject incomplete collector state before rendering any project.
export proc render(data: Any, machine: Bool) -> Result[Map[Any], Error] {
  let raw = data.require(List[Map[Any]])?
  fail "invalid project list" if raw.len() > 256
  let decoded: List[Map[Any]] = collect {
    for original in raw {
      var row = original
      var state = row.get("collector")?.require(Map[Any])?
      for key in ["lastError", "lastRunAtMs", "lastSuccessAtMs"] {
        fail "missing collector field" if !(key in state)
      }
      for key in ["lastRunAtMs", "lastSuccessAtMs"] {
        let timestamp = state.get(key)?
        if timestamp is Float {
          let value = timestamp
          fail "invalid collector time" if value < 0.0 or value > 9007199254740991.0
          let integer = value.floor()?
          fail "invalid collector time" if value != integer.float()
          state[key] = integer
        }
      }
      row["collector"] = state
      yield row
    }
  }
  let items = decoded.require(List[Project])?
  fail "invalid project list" if !valid(items)
  let ordered = items |> sort-by .id |> collect()
  if !machine {
    if items.is_empty() {
      print "no projects configured"
    } else {
      var rows = [["project", "worker", "collector", "last success"]]
      for item in ordered {
        let state = item.collector
        rows += [
          [item.id, item.worker, if state.stale { "stale" } else { "fresh" }, project_timestamp(state.lastSuccessAtMs)?],
        ]
      }
      display.table(rows)
    }
  }
  let output = collect {
    for item in ordered {
      let state = item.collector
      let probes = collect {
        for probe in item.probes { yield {name: probe.name, url: probe.url} }
      }
      yield {
        id: item.id, name: item.name, worker: item.worker, workerBilling: item.workerBilling,
        buckets: item.buckets, durableObjectNamespaces: item.durableObjectNamespaces,
        d1Databases: item.d1Databases, probes: probes,
        collector: {lastRunAtMs: state.lastRunAtMs, lastSuccessAtMs: state.lastSuccessAtMs, lastError: state.lastError, stale: state.stale},
      }
    }
  }
  Ok({projects: output})
}
