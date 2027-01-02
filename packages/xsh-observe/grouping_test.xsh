use observe_failures
use observe_grouping
use observe_model
use test_support

type FrameExpected = {fn: Str?, file: Str, line: Int, column: Int}

test stack_frames_normalize_to_stable_files {
  let frames = observe_grouping.parse_stack("    at failB (../../../../../../src/index.ts:15:13)\n    at Store.fetch (../../../../../../src/index.ts:36:34)")
  assert frames.len() == 2
  assert frames[0].fn == "failB" and frames[0].file == "src/index.ts" and frames[0].line == 15 and frames[0].column == 13
  assert frames[1].fn == "Store.fetch" and frames[1].file == "src/index.ts" and frames[1].line == 36 and frames[1].column == 34
  let app = observe_grouping.parse_stack("AppError: cause\n    at failA (index.js:183:27)\n    at Object.fetch (index.js:1130:15)")
  assert app.len() == 2
  assert app[0].fn == "failA" and app[0].file == "index.js"
  assert app[1].fn == "fetch" and app[1].file == "index.js"
  let deep = observe_grouping.parse_stack("    at deepThrow (file:///Users/someone/project/src/producer.mjs:9:27)\n    at async node:internal/run:1:1")
  assert deep[0].fn == "deepThrow" and deep[0].file == "src/producer.mjs" and deep[0].line == 9 and deep[0].column == 27
}

test utf8_truncation_never_splits_a_character {
  assert observe_model.truncate_utf8("aé😀b", 1) == "a"
  assert observe_model.truncate_utf8("aé😀b", 2) == "a"
  assert observe_model.truncate_utf8("aé😀b", 3) == "aé"
  assert observe_model.truncate_utf8("aé😀b", 6) == "aé"
  assert observe_model.truncate_utf8("aé😀b", 7) == "aé😀"
}

test grouping_key_depends_on_service_operation_and_code {
  let event = test_support.make_event("one-event", 1793966340000, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"))
  let second = test_support.make_event("another-event", 1793966340000, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"))
  let other_operation = test_support.make_event("one-event", 1793966340000, operation: "note.search", outcome: "error", error: observe_model.ExternalError(code: "db.timeout"))
  let a = observe_failures.receive_events("tansu", [event, second, other_operation])
  let other_service = observe_failures.receive_events("niceforge", [event])
  let fa = a[0].failure ?? observe_failures.ApplicationFailure(fingerprint: "", invocationKey: "", code: "", prepared: null)
  let fb = a[1].failure ?? fa
  let fc = a[2].failure ?? fa
  let fs = other_service[0].failure ?? fa
  assert observe_model.FINGERPRINT.matches(fa.fingerprint)
  assert fa.fingerprint == fb.fingerprint
  assert fa.invocationKey != fb.invocationKey
  assert fa.fingerprint != fc.fingerprint
  assert fa.fingerprint != fs.fingerprint
  let ok = observe_failures.receive_events("tansu", [test_support.make_event("ok-event", 1793966340000, outcome: "error")])
  assert ok[0].failure == null
}
