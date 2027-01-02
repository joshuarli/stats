##! Build the Node statsctl bundle and record its checksum.
use statsctl_build

let script = process.script_path()?
let repo = script.resolve()?.parent().parent()
exit statsctl_build.build(repo)?
