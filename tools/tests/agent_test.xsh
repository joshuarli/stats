##! The Rust and XSH agents, and the deployed smoke, against a real receiver on the local stack.
use local

type Registered = {hostId: Str, token: Str}
type Agent = {config: Path, token: Path}
type Sample = {seq: Str, atMs: Str, monoMs: Str, cpu: Any, mem: Any}
type Latest = {sample: Sample}
type Software = {agent: Str}
type Described = {system: Software}

proc call(method: Str, url: Str, body: Str = "") -> Result[NetResponse, Error] {
  net.request({method: method, url: url, body: bytes.from_text(body), timeout: 10s, headers: [{name: "Content-Type", value: "application/json"}], max_body_bytes: 1048576})
}

proc read(url: Str) -> Result[Str, Error] {
  let answer = call("GET", url)?
  fail f"{url} answered {answer.status}" when answer.status != 200
  answer.body.utf8()
}

proc register(stack: local.Stack, name: Str) -> Result[Registered, Error] {
  let created = call("POST", stack.statsUrl + "/api/v1/admin/hosts", json.encode({name: name})?)?
  fail f"registration answered {created.status}" when created.status != 201
  json.decode(created.body.utf8()?)?.require(Registered)
}

proc configure(directory: Path, endpoint: Str, host: Registered, sample_ms: Int) -> Result[Agent, Error] {
  let token = directory / f"{host.hostId}.token"
  let config = directory / f"{host.hostId}.json"
  token.write(host.token)?
  config.write(json.encode({
    endpoint: endpoint, hostId: host.hostId, tokenFile: token.resolve()?.display(), sampleIntervalMs: sample_ms,
    uploadIntervalMs: 10000, maxQueueSamples: 16, requestTimeoutMs: 5000,
  })?)?
  for file in [token, config] { file.chmod(0o600)? }
  Ok(Agent(config:, token:))
}

# Runs an agent for a while, stops it with SIGTERM and returns what it logged.
proc ran(directory: Path, argv: List[Str], length: Duration) -> Result[Str, Error] {
  let log = directory / "agent.log"
  let child = spawn process.command_argv(argv[0], argv, stdout: log, stderr: log)?
  defer { let _ = child.cancel(signal: "KILL", kill_after: 0ms) }
  time.sleep(length)?
  process.kill(child.pid, "TERM")?
  guard let finished = process.wait_timeout([child], 15s)? else { fail "the agent did not stop" }
  let output = log.read_text()?
  fail output when (finished.status.exit_code() ?? -1) != 0
  Ok(output)
}

proc rust_agent() -> Result[Str, Error] {
  if let Ok(named) = env.get("STATS_AGENT_BIN") { return Ok(named) }
  run cargo build --quiet --manifest-path agent/Cargo.toml
  Ok("agent/target/debug/stats")
}

test the_deployed_smoke_passes_against_a_live_server { |ctx|
  let stack = local.start(test.temp_dir(ctx, name: "local-stack")?)?
  defer { let _ = local.stop(stack) }
  let smoke = process.capture(process.command_argv("xsh", ["xsh", "deploy/deployed-smoke.xsh"], env: {STATS_URL: stack.statsUrl}))?
  assert smoke.status.ok, smoke.stderr.decode_lossy()
}

test an_agent_batch_survives_a_restart_and_a_kill { |ctx|
  let agent = rust_agent()?
  let directory = test.temp_dir(ctx, name: "local-stack")?
  let first = local.start(directory)?
  defer { let _ = local.stop(first) }
  let host = register(first, "agent-e2e")?
  let files = configure(directory, first.ingestOrigin, host, 15000)?
  let output = ran(directory, [agent, "--config", files.config.display()], 1500ms)?
  assert "accepted=1 duplicates=0 rejected_by_server=0 dropped_local=0 upload_failures=0" in output, output
  assert host.token not in output

  let latest = f"/api/v1/hosts/{host.hostId}/latest"
  let stored = read(first.statsUrl + latest)?
  let sample = json.decode(stored)?.require(Latest)?.sample
  assert sample.seq as Int == sample.monoMs as Int / 1000
  let described = json.decode(read(f"{first.statsUrl}/api/v1/hosts/{host.hostId}/system")?)?.require(Described)?
  assert rx"^[0-9]+\.[0-9]+\.[0-9]+".matches(described.system.agent)

  local.stop(first)?
  let second = local.start(directory)?
  defer { let _ = local.stop(second) }
  assert read(second.statsUrl + latest)? == stored
  process.kill(second.serverPid, "KILL")?
  local.stop(second)?
  let third = local.start(directory)?
  defer { let _ = local.stop(third) }
  assert read(third.statsUrl + latest)? == stored
  assert host.token not in (directory / "state/server.log").read_text()?
}

test the_xsh_agent_refuses_an_open_token_file_and_delivers { |ctx|
  if system.uname()?.sysname != "Linux" { test.skip("the XSH agent reads Linux procfs") }
  let directory = test.temp_dir(ctx, name: "local-stack")?
  let stack = local.start(directory)?
  defer { let _ = local.stop(stack) }
  let host = register(stack, "xsh-agent")?
  let files = configure(directory, stack.ingestOrigin, host, 15000)?
  let argv = ["xsh", "packages/xsh-wire/agent.xsh", "start", files.config.display()]
  files.token.chmod(0o640)?
  let refused = process.capture(process.command_argv("xsh", argv))?
  let reason = refused.stdout.decode_lossy() + refused.stderr.decode_lossy()
  assert !refused.status.ok and "must be owner-only" in reason, reason
  assert host.token not in reason

  files.token.chmod(0o600)?
  let output = ran(directory, argv, 17s)?
  assert "telemetry stopped: sampled=2 sample_failures=0 accepted=2 duplicates=0 rejected_by_server=0 dropped_local=0 upload_failures=0" in output, output
  assert host.token not in output
  let sample = json.decode(read(f"{stack.statsUrl}/api/v1/hosts/{host.hostId}/latest")?)?.require(Latest)?.sample
  assert sample.seq as Int == sample.monoMs as Int / 1000
}
