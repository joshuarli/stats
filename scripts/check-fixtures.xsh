##! Validate the fixture corpus and cross-language constants.
use fixtures

let script = process.script_path()?
let root = script.resolve()?.parent().parent()
exit fixtures.check_and_report(root)?
