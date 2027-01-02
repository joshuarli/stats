##! Shared command result: payload, rendered lines, exit status and envelope metadata.

## One command's result before output formatting.
export type Outcome = {payload: Any, lines: List[Str], exit: Int, meta: Map[Any], printed: Bool}
## Parsed command options, resolved origin and clock shared by handlers.
export type Context = {command: Str, origin: Str, now: Int, values: Map[Str], flags: Map[Bool]}

## A result that the main loop renders as JSON or text.
export pure result(payload: Any, lines: List[Str], meta: Map[Any], exit = 0) -> Outcome {
  Outcome(payload:, lines:, exit:, meta:, printed: false)
}

## A legacy handler already printed its output and returns only a status.
export pure completed(exit: Int) -> Outcome {
  Outcome(payload: null, lines: [], exit:, meta: {}, printed: true)
}

## The string value of a named option, or null when absent.
export pure option(context: Context, name: Str) -> Str? {
  if let Ok(value) = context.values.get(name) { return value }
  null
}

## Whether a named boolean option was given.
export pure flag(context: Context, name: Str) -> Bool {
  if let Ok(value) = context.flags.get(name) { return value }
  false
}
