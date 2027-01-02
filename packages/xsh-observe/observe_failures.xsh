##! Application failure grouping records derived from decoded events.
use observe_grouping
use observe_model

## A prepared error grouping input.
export type PreparedError = {ordinal: Int, source: Str, operation: Str?, name: Str, message: Str?, frames: List[observe_model.StackFrame], fingerprint: Str}
## The issue grouping facts of one failed application event.
export type ApplicationFailure = {fingerprint: Str, invocationKey: Str, code: Str, prepared: PreparedError?}
## A received event paired with its derived application failure.
export type ReceivedEvent = {event: observe_model.ExternalEvent, failure: ApplicationFailure?}

pure nul() -> Str {
  bytes.from_ints([0]).utf8() ?? ""
}

pure prepare_error(operation: Str?, name_raw: Str, message_raw: Str, stack: Str, ordinal: Int) -> PreparedError {
  let name = observe_model.truncate_utf8(name_raw, observe_model.MAX_NAME_BYTES)
  let message = observe_grouping.redacted_message(name, message_raw)
  let frames = observe_grouping.parse_stack(observe_model.truncate_utf8(stack, observe_model.MAX_STACK_BYTES))
  let print = observe_grouping.fingerprint(operation, name, message, frames)
  PreparedError(ordinal:, source: "caught", operation:, name:, message:, frames:, fingerprint: print)
}

## Derives the issue and occurrence identity of one event, when it carries an error.
export pure failure_of(service: Str, event: observe_model.ExternalEvent) -> ApplicationFailure? {
  guard let failure = event.error else { return null }
  let sep = nul()
  let fingerprint = observe_grouping.sha256_hex([observe_grouping.GROUPING_VERSION, "application", service, event.operation, failure.code].join(sep))
  let key = observe_grouping.sha256_hex([observe_grouping.GROUPING_VERSION, "application-occurrence", service, event.eventId, f"{event.atMs}"].join(sep))
  let invocation_key = key[0..32]
  guard let diagnostics = event.diagnostics else {
    return ApplicationFailure(fingerprint:, invocationKey: invocation_key, code: failure.code, prepared: null)
  }
  let prepared = prepare_error(event.operation, diagnostics.name, diagnostics.message, diagnostics.frames.join("\n"), 0)
  ApplicationFailure(fingerprint: prepared.fingerprint, invocationKey: invocation_key, code: failure.code, prepared:)
}

## Pairs each event with its application failure, if any.
export pure receive_events(service: Str, events: List[observe_model.ExternalEvent]) -> List[ReceivedEvent] {
  var received: List[ReceivedEvent] = []
  for event in events {
    received += [ReceivedEvent(event:, failure: failure_of(service, event))]
  }
  received
}
