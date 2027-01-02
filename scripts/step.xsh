##! Run one labelled command into a log and report its status.
use step

let script = process.script_path()?
let repo = script.resolve()?.parent().parent()
exit step.execute(repo, args)?
