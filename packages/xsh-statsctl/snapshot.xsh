##! Read the bounded, unobserved cost-snapshot subset without network access.
use display
use projects

## Snapshot failures contain no file contents or host paths.
export error SnapshotError = Invalid | TooLarge | HashMismatch | Unsupported | Unreadable

## A window from the captured resolution.
export type Window = {fromMs: Int, toMs: Int}
## Captured windows, including the month-to-date selection.
export type Windows = {current: Window, previous: Window, monthToDate: Bool}
## A captured note.
export type Note = {code: Str, message: Str}
## Request counters recorded by the capture.
export type RequestCounts = {shared: Int, project: Int}
## A captured probe target.
export type Probe = {name: Str, url: Str}
## Collector state as captured, including explicit null fields.
export type Collector = {lastRunAtMs: Int?, lastSuccessAtMs: Int?, lastError: Str?, stale: Bool}
## Billing model selected by the captured project.
export enum WorkerBilling: Str { RequestsAndCpu = "requests-and-cpu", CpuOnly = "cpu-only" }
## Validated project identity and configuration.
export type Project = {id: Str, name: Str, worker: Str, workerBilling: WorkerBilling, buckets: List[Str], durableObjectNamespaces: List[Str], d1Databases: List[Str], probes: List[Probe], collector: Collector}
## Validated snapshot data. Observed methods are deliberately outside this slice.
export type Snapshot = {capturedAtMs: Int, project: Project, windows: Windows, notes: List[Note], requests: RequestCounts, current: Bytes, previous: Bytes?}

type Resolution = {capturedAtMs: Any, windows: Map[Any], notes: List[Map[Any]], requests: Map[Any]}
type Encoded = {text: Str, nodes: Int, objects: Int}
enum InputName: Str { ProjectInput = "project", ResolutionInput = "resolution", Current = "history.current", Previous = "history.previous", Methods = "observe.methods" }
enum Encoding: Str { Json = "json", Base64 = "base64" }

pure number(value: Any) -> Result[Int, Error] {
  if let Ok(n) = value.require(Int) {
    fail "invalid integer" if n < 0 or n > 9007199254740991
    return Ok(n)
  }
  let n = value.require(Float)?
  fail "invalid integer" if n < 0.0 or n > 9007199254740991.0
  let whole = n.floor()?
  fail "invalid integer" if whole.float() != n
  Ok(whole)
}

# JSON.stringify preserves object insertion order. Only safe integers are
# supported here: unverified float rendering or index-key order must not be
# used to decide a digest. This limit leaves the ordinary resolution/project
# input usable while rejecting other values rather than changing their hash.
pure ordered(value: Any, source: Str, path: List[Union[Str, Int]], depth: Int, nodes_left: Int, objects_left: Int) -> Result[Encoded, Error] {
  return Err(SnapshotError.Unsupported("snapshot structure exceeds supported bounds")) if depth > 12 or nodes_left < 1
  if value == null or value is Str or value is Bool { return Ok(Encoded(text: json.encode(value)?, nodes: 1, objects: 0)) }
  if value is Int {
    let n = value
    return Err(SnapshotError.Unsupported("snapshot number outside supported bounds")) if n < -9007199254740991 or n > 9007199254740991
    return Ok(Encoded(text: json.encode(value)?, nodes: 1, objects: 0))
  }
  if value is Float { return Err(SnapshotError.Unsupported("snapshot floating point JSON is not supported")) }
  if let Ok(items) = value.require(List[Any]) {
    return Err(SnapshotError.Unsupported("snapshot array exceeds supported bounds")) if items.len() > 1024
    var count = 1
    var objects = 0
    let parts: List[Str] = collect {
      for i in range(items.len()) {
        let item = ordered(items[i], source, [@path, i], depth + 1, nodes_left - count, objects_left - objects)?
        count += item.nodes
        objects += item.objects
        yield item.text
      }
    }
    return Ok(Encoded(text: "[" + parts.join(",") + "]", nodes: count, objects:))
  }
  return Err(SnapshotError.Unsupported("snapshot object count exceeds supported bounds")) if objects_left < 1
  let fields = value.require(Map[Any])?
  let names = json.declared_keys(source, path:)?
  return Err(SnapshotError.Unsupported("snapshot object exceeds supported bounds")) if names.len() > 128
  var count = 1
  var objects = 1
  let parts: List[Str] = collect {
    for name in names {
      return Err(SnapshotError.Unsupported("snapshot numeric keys are not supported")) when rx"^[0-9]+$".matches(name)
      let item = ordered(
        fields.get(name)?,
        source,
        [@path, name],
        depth + 1,
        nodes_left - count,
        objects_left - objects,
      )?
      count += item.nodes
      objects += item.objects
      yield json.encode(name)? + ":" + item.text
    }
  }
  Ok(Encoded(text: "{" + parts.join(",") + "}", nodes: count, objects:))
}

pure window(value: Any) -> Result[Window, Error] {
  let fields = value.require(Map[Any])?
  Ok(Window(fromMs: number(fields.get("fromMs")?)?, toMs: number(fields.get("toMs")?)?))
}

proc decode_inner(source: Str) -> Result[Snapshot, Error] {
  let fields = json.decode(source)?.require(Map[Any])?
  fail "snapshot schema differs" if fields.get("schema")?.require(Str)? != "statsctl-snapshot/1"
  fail "snapshot pricing revision differs" if fields.get("pricingRevision")?.require(Str)? != "2026-11-05"
  fail "snapshot measurement revision differs" if fields.get("measurementRevision")?.require(Str)? != "1"
  let inputs = fields.get("inputs")?.require(List[Map[Any]])?
  fail "too many snapshot inputs" if inputs.len() > 16
  var seen: List[InputName] = []
  var project: Any = null
  var resolution: Any = null
  var current = null
  var previous = null
  for i in range(inputs.len()) {
    let row = inputs[i]
    let label = row.get("name")?.require(Str)?
    let digest = row.get("sha256")?.require(Str)?
    fail "invalid snapshot input" if display.width(label) > 64 or display.width(digest) > 64
    guard let name = label.require(InputName) else { return Err(SnapshotError.Unsupported("snapshot input is not supported")) }
    fail "duplicate snapshot input" if name in seen
    seen += [name]
    let encoding = row.get("encoding")?.require(Encoding)?
    let data = row.get("data")?
    if name == .Methods { return Err(SnapshotError.Unsupported("observed methods are not supported")) }
    if name == .ProjectInput or name == .ResolutionInput {
      fail "wrong snapshot encoding" if encoding != .Json
      let encoded = ordered(data, source, ["inputs", i, "data"], 0, 4096, 256)?
      return Err(SnapshotError.HashMismatch("snapshot input digest differs")) if hash.sha256(bytes.from_text(encoded.text)).hex() != digest
      if name == .ProjectInput { project = data } else { resolution = data }
    } else {
      fail "wrong snapshot encoding" if encoding != .Base64
      let text = data.require(Str)?
      let frame = text.base64_decode()?
      fail "noncanonical base64" if frame.base64() != text
      return Err(SnapshotError.HashMismatch("snapshot input digest differs")) if hash.sha256(frame).hex() != digest
      if name == .Current { current = frame } else { previous = frame }
    }
  }
  fail "snapshot missing required input" if project == null or resolution == null or current == null
  let decoded = projects.render([project], true)?
  let rows = decoded.get("projects")?.require(List[Project])?
  fail "invalid snapshot project" if rows.len() != 1
  let selected = rows[0]
  let identities = fields.get("identities")?.require(Map[Any])?
  fail "snapshot project identity differs" if identities.get("worker")?.require(Str)? != selected.worker
  fail "snapshot project identity differs" if identities.get("buckets")?.require(List[Str])? != selected.buckets
  fail "snapshot project identity differs" if identities.get("durableObjectNamespaces")?.require(List[Str])? != selected.durableObjectNamespaces
  fail "snapshot project identity differs" if identities.get("d1Databases")?.require(List[Str])? != selected.d1Databases
  let resolved = resolution.require(Resolution)?
  let windows = Windows(current: window(resolved.windows.get("current")?)?, previous: window(resolved.windows.get("previous")?)?, monthToDate: resolved.windows.get("monthToDate")?.require()?)
  fail "too many snapshot notes" if resolved.notes.len() > 64
  let notes: List[Note] = collect {
    for row in resolved.notes {
      let code = row.get("code")?.require(Str)?
      let message = row.get("message")?.require(Str)?
      fail "invalid snapshot note" if display.width(code) > 128 or display.width(message) > 1024
      yield Note(code:, message:)
    }
  }
  let requests = RequestCounts(shared: number(resolved.requests.get("shared")?)?, project: number(resolved.requests.get("project")?)?)
  Ok(Snapshot(capturedAtMs: number(resolved.capturedAtMs)?, project: selected, windows:, notes:, requests:, current:, previous:))
}

## Decode a snapshot whose JSON inputs use the supported integer-only subset.
export proc parse(source: Str) -> Result[Snapshot, Error] {
  return Err(SnapshotError.TooLarge("snapshot exceeds 4 MiB")) if source.byte_len() > 4194304
  match decode_inner(source) {
    Ok(value) => Ok(value)
    Err(SnapshotError.Unsupported {..}) => Err(SnapshotError.Unsupported("snapshot contains unsupported data"))
    Err(SnapshotError.HashMismatch {..}) => Err(SnapshotError.HashMismatch("snapshot input digest differs"))
    else => Err(SnapshotError.Invalid("snapshot is invalid"))
  }
}

## Read one regular file below a caller-owned root, without following symlinks.
export proc read(root: FsRoot, file: RelPath) -> Result[Snapshot, Error] {
  guard let snapshot = root.read_regular(file, max_bytes: 4194304) else {
    return Err(SnapshotError.Unreadable("snapshot cannot be read"))
  }
  guard let text = snapshot.data.utf8() else { return Err(SnapshotError.Invalid("snapshot is invalid")) }
  parse(text)
}
