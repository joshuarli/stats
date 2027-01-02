##! Stack normalization, error grouping and message redaction ported from observe/core.
use observe_model

## Grouping algorithm version tag.
export const GROUPING_VERSION = "observe.group.v1"

const FRAME_WITH_FUNCTION = rx"^[ \t\n\v\f\r\u{00a0}\u{1680}\u{2000}-\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}\u{feff}]*at (?:async )?([^\n\r\u{2028}\u{2029}]+?) \(([^\n\r\u{2028}\u{2029}]+):(\d+):(\d+)\)$"
const FRAME_WITHOUT_FUNCTION = rx"^[ \t\n\v\f\r\u{00a0}\u{1680}\u{2000}-\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}\u{feff}]*at (?:async )?([^\n\r\u{2028}\u{2029}]+):(\d+):(\d+)$"
const RUNTIME_FILE = rx"^(?:node:|cloudflare:|internal[/:]|native\b|<anonymous>$)"
const AS_SUFFIX = rx" \[as [^\]]+\]$"
const URL_TAIL = rx"[?#].*$"
const LONG_HEX = rx"(?i)\b[0-9a-f]{8,}\b"
const DIGITS = rx"\d+"
const DIGITS_ONLY = rx"^[0-9]+$"
const LEADING_ZEROES = rx"^0+"
const INT64_MAX = 9223372036854775807

pure parse_field_number(text: Str) -> Int? {
  if !DIGITS_ONLY.matches(text) { return null }
  let digits = LEADING_ZEROES.replace(text, with: "")
  if digits == "" { return 0 }
  match digits.parse_int_decimal() {
    Ok(value) => value
    Err(_) => INT64_MAX
  }
}

## Parses stack text into at most MAX_FRAMES_PER_ERROR normalized frames.
export pure parse_stack(stack: Str) -> List[observe_model.StackFrame] {
  var frames: List[observe_model.StackFrame] = []
  for raw in stack.split("\n") {
    let named = FRAME_WITH_FUNCTION.captures(raw)
    var frame: observe_model.StackFrame? = null
    if !named.is_empty() {
      let fn = normalize_function(named[1])
      frame = observe_model.StackFrame(fn: fn, file: normalize_file(named[2]), line: parse_field_number(named[3]) ?? 0, column: parse_field_number(named[4]) ?? 0)
    } else {
      let bare = FRAME_WITHOUT_FUNCTION.captures(raw)
      if !bare.is_empty() {
        frame = observe_model.StackFrame(fn: null, file: normalize_file(bare[1]), line: parse_field_number(bare[2]) ?? 0, column: parse_field_number(bare[3]) ?? 0)
      }
    }
    if let found = frame {
      frames += [found]
      if frames.len() == observe_model.MAX_FRAMES_PER_ERROR { break }
    }
  }
  frames
}

pure normalize_function(fn: Str) -> Str {
  var result = fn
  if result.starts_with("Object.") { result = result[7..] }
  AS_SUFFIX.replace(result, with: "")
}

pure last_index(text: Str, needle: Str) -> Int? {
  var found: Int? = null
  var cursor = 0
  while cursor <= text.byte_len() {
    if let at = text.find(needle, start: cursor) {
      found = at
      cursor = at + 1
    } else { break }
  }
  found
}

## Normalizes a source path to a stable file label.
export pure normalize_file(file: Str) -> Str {
  var path = URL_TAIL.replace(file, with: "")
  if path.starts_with("file://") { path = path[7..] }
  if let source = last_index(path, "/src/") { return path.byte_slice(source + 1) }
  if path.starts_with("src/") { return path }
  if let slash = last_index(path, "/") { return path.byte_slice(slash + 1) }
  path
}

## True when a frame is application code rather than runtime internals.
export pure is_in_app(frame: observe_model.StackFrame) -> Bool {
  !RUNTIME_FILE.matches(frame.file)
}

## Serializes normalized frames for occurrence storage.
export pure format_frames(frames: List[observe_model.StackFrame]) -> Str {
  var rows: List[Str] = []
  for frame in frames {
    let fn = if frame.fn == null { "?" } else { clean_field(frame.fn ?? "") }
    rows += [f"{fn}\t{clean_field(frame.file)}\t{frame.line}\t{frame.column}"]
  }
  rows.join("\n")
}

pure clean_field(text: Str) -> Str {
  text.replace("\t", with: " ").replace("\n", with: " ").replace("\r", with: " ")
}

## Parses occurrence storage frames.
export pure read_frames(text: Str) -> Result[List[observe_model.StackFrame], Error] {
  if text == "" { return Ok([]) }
  var frames: List[observe_model.StackFrame] = []
  for row in text.split("\n") {
    let fields = row.split("\t")
    if fields.len() != 4 { return Err(observe_model.StoreError.Invalid("stored frame is malformed")) }
    guard let line = parse_field_number(fields[2]) else { return Err(observe_model.StoreError.Invalid("stored frame is malformed")) }
    guard let column = parse_field_number(fields[3]) else { return Err(observe_model.StoreError.Invalid("stored frame is malformed")) }
    let fn = if fields[0] == "?" { null } else { fields[0] }
    frames += [observe_model.StackFrame(fn:, file: fields[1], line:, column:)]
  }
  Ok(frames)
}

## SHA-256 hex digest of UTF-8 text.
export pure sha256_hex(text: Str) -> Str {
  hash.sha256(bytes.from_text(text)).hex()
}

## Normalizes message digits and long hex runs for grouping.
export pure normalize_message(message: Str) -> Str {
  let first = LONG_HEX.replace(message, with: "x")
  DIGITS.replace(first, with: "0")
}

## Stable issue fingerprint from operation, name, frames or normalized message.
export pure fingerprint(operation: Str?, name: Str, message: Str?, frames: List[observe_model.StackFrame]) -> Str {
  var selected: List[observe_model.StackFrame] = []
  for frame in frames {
    if is_in_app(frame) {
      selected += [frame]
      if selected.len() == observe_model.GROUPING_FRAMES { break }
    }
  }
  let nul = bytes.from_ints([0]).utf8() ?? ""
  var parts: List[Str] = []
  if !selected.is_empty() {
    parts = [GROUPING_VERSION, "frames", operation ?? "", name]
    for frame in selected { parts += [frame.fn ?? frame.file] }
  } else {
    parts = [GROUPING_VERSION, "message", operation ?? "", name, normalize_message(message ?? "")]
  }
  sha256_hex(parts.join(nul))
}

## Representative in-app frame text for an issue.
export pure representative_frame(frames: List[observe_model.StackFrame]) -> Str? {
  for frame in frames {
    if is_in_app(frame) {
      return f"{frame.fn ?? "?"} ({frame.file}:{frame.line})"
    }
  }
  null
}

## Redacts a message unless the error name is explicitly safe; the default policy keeps none.
export pure redacted_message(name: Str, message: Str, safe_names: List[Str] = []) -> Str? {
  if name in safe_names { return observe_model.truncate_utf8(message, observe_model.MAX_MESSAGE_BYTES) }
  null
}

## Builds normalized frames from a diagnostics frame list joined by newlines.
export pure diagnostics_frames(joined: Str) -> List[observe_model.StackFrame] {
  parse_stack(observe_model.truncate_utf8(joined, observe_model.MAX_STACK_BYTES))
}
