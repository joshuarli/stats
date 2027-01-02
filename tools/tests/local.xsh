##! Starts and stops the local stack for tests.

## One running local stack.
export type Stack = {child: ProcessHandle, directory: Path, statsUrl: Str, ingestOrigin: Str, hostId: Str, healthUrl: Str, serverPid: Int}
type Ready = {statsUrl: Str, ingestOrigin: Str, hostId: Str, healthUrl: Str, serverPid: Int}

proc ready(directory: Path) -> Result[Ready, Error] {
  for _ in range(1500) {
    let text = (directory / "ready.json").read_text() ?? ""
    if text.ends_with("\n") { return json.decode(text)?.require(Ready) }
    time.sleep(20ms)?
  }
  fail (directory / "stack.err").read_text()?
}

## Start the stack on a directory, which keeps its data between starts.
export proc start(directory: Path) -> Result[Stack, Error] {
  (directory / "ready.json").write("")?
  let argv = ["xsh", "tools/local_stack.xsh", "--", (directory / "state").display()]
  let command = process.command_argv("xsh", argv, stdout: directory / "ready.json", stderr: directory / "stack.err")
  let child = spawn command?
  let found = ready(directory)?
  Ok(Stack(child:, directory:, statsUrl: found.statsUrl, ingestOrigin: found.ingestOrigin, hostId: found.hostId, healthUrl: found.healthUrl, serverPid: found.serverPid))
}

## Stop the stack and its server.
export proc stop(stack: Stack) -> Result[Unit, Error] {
  let _ = stack.child.cancel(signal: "TERM", kill_after: 15s)?
  Ok(())
}
