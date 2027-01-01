##! Bounded offline replay of the observer's statsctl hosts check.

## Result and original JSON evidence when the child produced readable JSON.
export type Observation = {ok: Bool, wire: Map[Any]}

pure units(data: Bytes) -> Result[Int, Error] {
  let text = data.utf8()?
  var extra = 0
  for i in range(data.len()) {
    let byte = bytes.unpack_le(data, 1, offset: i)?
    if byte >= 240 and byte <= 244 { extra += 1 }
  }
  Ok(text.count_chars() + extra)
}

## Interpret one completed statsctl invocation without changing its JSON evidence.
export pure interpret(code_ok: Bool, data: Bytes) -> Result[Observation, Error] {
  var wire: Map[Any] = {ok: false}
  let length = units(data) ?? -1
  return Ok(Observation(ok: false, wire:)) when length < 0 or length > 65536
  let decoded = json.decode(data.utf8()?)
  return Ok(Observation(ok: false, wire:)) when decoded is Err(_)
  let value = decoded?
  let envelope = value.require(Map[Any]) ?? {}
  let payload = (envelope.get("payload") ?? null).require(Map[Any]) ?? {}
  let hosts = (payload.get("hosts") ?? null).require(List[Any])
  let ok = code_ok and hosts is Ok(_)
  wire["ok"] = ok
  wire["result"] = value
  Ok(Observation(ok:, wire:))
}

proc capture(command: Command) -> Result[Observation, Error] {
  let captured = process.capture(command, max_output: 262144)
  if let Err(problem) = captured {
    return Err(problem) when problem is Canceled
    return Ok(Observation(ok: false, wire: {ok: false}))
  }
  let result = captured?
  interpret(result.status.ok, result.stdout)
}

## Invoke the owned statsctl executable with fixed arguments and a bounded deadline.
export proc check(executable: Path, hosts: Str, timeout: Duration = 60s) [process, error] -> Result[Observation, Error] {
  capture(process.command_argv(executable, [executable.display(), "check", "hosts", "--hosts", hosts, "--json"], stderr: p"/dev/null", timeout:))
}

## Invoke the XSH statsctl source against an explicitly selected loopback origin.
export proc check_xsh(runtime: Path, script: Path, origin: Str, hosts: Str, timeout: Duration = 60s) [process, error] -> Result[Observation, Error] {
  guard rx"\Ahttp://(127\.0\.0\.1|localhost):[1-9][0-9]{0,4}\z".matches(origin) and (origin.split(":")[2].parse_int() ?? 0) <= 65535 else { fail "invalid loopback origin" }
  let args = [runtime.display(), script.display(), "--", "check", "hosts", "--hosts", hosts, "--json", "--origin", origin]
  capture(process.command_argv(runtime, args, stderr: p"/dev/null", timeout:))
}
