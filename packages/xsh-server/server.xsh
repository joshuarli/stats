##! Production Stats server: HTTP listener, worker pool, scheduler and shutdown.
use config
use dispatch
use http
use jobs
use metrics
use runtime
use schema

const SOCKET_PROBE_TIMEOUT = 100ms
const ACCEPT_TIMEOUT = 50ms
const STOP_DEADLINE_NS = 9000000000

type Listener = {
  tcp: TcpListener?, fd: Int, socket: Path?, loopback: Bool, transport: Str,
}
type Env = {
  config: config.Config, listener: Listener, assets_dir: Path, state_path: Path,
  metrics_database: Path, installation_version: Int, start_time_ms: Int,
}
## Configuration or startup failure with the exit status the Node release uses.
error StartupError = ConfigProblem | Fatal

pure is_loopback(host: Str) -> Bool {
  host == "::1" or host.starts_with("127.")
}

proc setup_listener(settings: config.Config) [fs, net, process, error] -> Result[Listener, StartupError] {
  if settings.listen.kind == .Tcp {
    let tcp = match net.listen(settings.listen.host, settings.listen.port) {
      Ok(value) => value
      Err(error) => { return Err(StartupError.Fatal(error.message), cause: error) }
    }
    return Ok(Listener(tcp: tcp, fd: -1, socket: null, loopback: is_loopback(settings.listen.host), transport: "tcp"))
  }
  guard let socket = settings.listen.path else { return Err(StartupError.Fatal("missing socket path")) }
  let kind = match socket.kind() {
    Ok(value) => value
    Err(error) => { return Err(StartupError.Fatal(error.message), cause: error) }
  }
  if kind != null and kind != "socket" {
    return Err(StartupError.ConfigProblem(f"STATS_LISTEN {socket.display()} exists and is not a socket"))
  }
  if kind == "socket" {
    match unix.connect_stream(socket, SOCKET_PROBE_TIMEOUT) {
      Ok(connection) => {
        let _ = unix.close_fd(connection)
        return Err(StartupError.ConfigProblem(f"STATS_LISTEN {socket.display()} is in use by another server"))
      }
      Err(_) => {
        let _ = match socket.unlink() {
          Ok(_) => 0
          Err(error) => { return Err(StartupError.Fatal(error.message), cause: error) }
        }
      }
    }
  }
  let descriptor = match unix.listen_stream(socket) {
    Ok(value) => value
    Err(error) => { return Err(StartupError.Fatal(error.message), cause: error) }
  }
  match socket.chmod(0o600) {
    Ok(_) => {}
    Err(error) => { return Err(StartupError.Fatal(error.message), cause: error) }
  }
  Ok(Listener(tcp: null, fd: descriptor, socket: socket, loopback: true, transport: "unix"))
}

proc serve_connection(wire: http.Wire, started: Int, worker_env: Env) [fs, env, net, process, time, io, error] -> Result[Int, Error] {
  let request = match http.read_request(wire, started) {
    Ok(value) => value
    Err(_) => {
      let failure = dispatch.framing_error()?
      let _ = match http.write_response(wire, failure, "GET") { Ok(_) => 0, Err(_) => 0 }
      return Ok(0)
    }
  }
  let context = dispatch.Context(
    database: worker_env.config.database_path, metrics_database: worker_env.metrics_database,
    assets_dir: worker_env.assets_dir, state_path: worker_env.state_path, auth: worker_env.config.auth,
    loopback: worker_env.listener.loopback, transport: worker_env.listener.transport,
    now_ms: time.now(), release: worker_env.config.release, source_commit: worker_env.config.source_commit,
    start_time_ms: worker_env.start_time_ms, installation_version: worker_env.installation_version,
  )
  let response = match dispatch.handle(request, context) {
    Ok(value) => value
    Err(error) => {
      let message_json = json.encode(error.message) ?? "\"\""
      eprint --flush f"""{{"event":"request_failed","method":{json.encode(request.method) ?? "\"\""},"path":{json.encode(request.path) ?? "\"\""},"message":{message_json}}}"""
      let internal = dispatch.framing_error()?
      let _ = match http.write_response(wire, http.Response(status: 500, media: "application/json", body: bytes.from_text(r"""{"error":{"code":"internal","message":"internal error"}}"""), headers: internal.headers), request.method) {
        Ok(_) => 0
        Err(_) => 0
      }
      return Ok(0)
    }
  }
  let delivered = if request.method == "HEAD" or response.status == 204 or response.status == 304 { 0 } else { response.body.len() }
  let _ = match http.write_response(wire, response, request.method) {
    Ok(_) => 0
    Err(_) => 0
  }
  Ok(delivered)
}

proc serve_tcp(connection: TcpConnection, slot: Int, worker_env: Env, state_map: SharedMap) [fs, env, net, process, time, io, error] {
  let started = match time.monotonic() { Ok(value) => value, Err(_) => 0 }
  let _ = runtime.worker_active(state_map, slot, true)
  defer { let _ = runtime.worker_active(state_map, slot, false) }
  let wire = http.Wire(tcp: connection, fd: -1)
  let delivered = match serve_connection(wire, started, worker_env) {
    Ok(value) => value
    Err(_) => 0
  }
  let _ = match connection.close() { Ok(_) => 0, Err(_) => 0 }
  let _ = runtime.worker_finish(state_map, slot, delivered, 1)
}

proc serve_unix(descriptor: Int, slot: Int, worker_env: Env, state_map: SharedMap) [fs, env, net, process, time, io, error] {
  defer { let _ = unix.close_fd(descriptor) }
  let started = match time.monotonic() { Ok(value) => value, Err(_) => 0 }
  let _ = runtime.worker_active(state_map, slot, true)
  defer { let _ = runtime.worker_active(state_map, slot, false) }
  let wire = http.Wire(tcp: null, fd: descriptor)
  let delivered = match serve_connection(wire, started, worker_env) {
    Ok(value) => value
    Err(_) => 0
  }
  let _ = runtime.worker_finish(state_map, slot, delivered, 1)
}

proc request_worker(slot: Int, worker_env: Env) [fs, env, net, process, time, io, error] -> Result[Int, Error] {
  with state_file = fs.open_file(worker_env.state_path)? {
    with state_map = fs.map_shared(state_file, runtime.STATE_BYTES)? {
      defer { let _ = runtime.mark_done(state_map, slot) }
      with worker_db = sqlite.open(worker_env.config.database_path, mode: .ReadWrite, busy_timeout: 1s)? {
        let _ = worker_db.execute("PRAGMA synchronous = FULL")?
        let _ = worker_db.query("PRAGMA busy_timeout = 1000")?
        while true {
          if runtime.shutdown_flag(state_map)? { break }
          if let tcp = worker_env.listener.tcp {
            match tcp.accept(timeout: ACCEPT_TIMEOUT) {
              Ok(connection) => { serve_tcp(connection, slot, worker_env, state_map) }
              Err(_) => { if runtime.shutdown_flag(state_map)? { break } }
            }
          } else {
            match unix.accept_stream(worker_env.listener.fd, ACCEPT_TIMEOUT) {
              Ok(descriptor) => { serve_unix(descriptor, slot, worker_env, state_map) }
              Err(_) => { if runtime.shutdown_flag(state_map)? { break } }
            }
          }
        }
      }
    }
  }
  Ok(slot)
}

proc scheduler_worker(worker_env: Env) [fs, env, net, process, time, io, error] -> Result[Int, Error] {
  match unix.signal_setup(["TERM", "INT"]) {
    Ok(_) => {}
    Err(error) => { return Err(error) }
  }
  if let socket = worker_env.listener.socket {
    print --flush f"""{{"event":"listening","socket":{json.encode(socket.display()) ?? "\"\""}}}"""
  } else if let tcp = worker_env.listener.tcp {
    print --flush f"""{{"event":"listening","host":{json.encode(tcp.host) ?? "\"\""},"port":{tcp.port}}}"""
  }
  with state_file = fs.open_file(worker_env.state_path)? {
    with state_map = fs.map_shared(state_file, runtime.STATE_BYTES)? {
      defer { let _ = runtime.mark_done(state_map, runtime.SCHEDULER_SLOT) }
      with installation = sqlite.open(worker_env.config.database_path, mode: .ReadWrite, busy_timeout: 1s)? {
        let _ = installation.execute("PRAGMA synchronous = FULL")?
        let _ = installation.query("PRAGMA busy_timeout = 1000")?
        with metric_store = sqlite.open(worker_env.metrics_database, mode: .ReadWrite, busy_timeout: 1s)? {
          let _ = metric_store.execute("PRAGMA synchronous = FULL")?
          let _ = metric_store.query("PRAGMA busy_timeout = 1000")?
          let identity = runtime.Identity(
            release: worker_env.config.release, sourceCommit: worker_env.config.source_commit, node: "xsh",
            schemas: runtime.Schemas(installation: worker_env.installation_version, applicationEvents: 1, observations: null),
          )
          var sample_state = metrics.fresh()
          match jobs.sample(worker_env.state_path, worker_env.config.database_path, worker_env.metrics_database, metric_store, identity, worker_env.start_time_ms, sample_state) {
            Ok(value) => { sample_state = value }
            Err(_) => { eprint --flush r"""{"event":"runtime_sample_failed","name":"sample"}""" }
          }
          var next_sample = time.now() + 10000
          var next_checkpoint = time.now() + 60000
          var next_probe = (time.now() / 60000 + 1) * 60000
          var next_retain = time.now() + 60000
          var stopping = false
          while !stopping {
            let signals = unix.take_signals()?
            if !signals.is_empty() {
              let raw = signals[0]
              let label = if raw == "TERM" or raw == "INT" { f"SIG{raw}" } else { raw }
              runtime.request_shutdown(state_map)?
              print --flush f"""{{"event":"stopping","signal":{json.encode(label) ?? "\"\""}}}"""
              stopping = true
              break
            }
            if runtime.shutdown_flag(state_map)? {
              stopping = true
              break
            }
            let now = time.now()
            if now >= next_sample {
              match jobs.sample(worker_env.state_path, worker_env.config.database_path, worker_env.metrics_database, metric_store, identity, worker_env.start_time_ms, sample_state) {
                Ok(value) => { sample_state = value }
                Err(_) => { eprint --flush r"""{"event":"runtime_sample_failed","name":"sample"}""" }
              }
              next_sample = now + 10000
            }
            if now >= next_checkpoint {
              match jobs.checkpoint(worker_env.state_path, worker_env.config.database_path, worker_env.metrics_database, installation, metric_store) {
                Ok(_) => {}
                Err(_) => { eprint --flush r"""{"event":"sqlite_checkpoint_failed","name":"SqliteError"}""" }
              }
              next_checkpoint = now + 60000
            }
            if now >= next_probe {
              match jobs.collect_probes(installation, worker_env.config.database_path, now) {
                Ok(_) => {}
                Err(_) => { eprint --flush r"""{"event":"service_probes_failed","name":"Error"}""" }
              }
              next_probe = (now / 60000 + 1) * 60000
            }
            if now >= next_retain {
              match jobs.retain(installation, worker_env.config.database_path, now) {
                Ok(_) => {}
                Err(_) => { eprint --flush r"""{"event":"alarm_failed","code":"internal"}""" }
              }
              next_retain = now + 60000
            }
            var next = next_sample
            if next_checkpoint < next { next = next_checkpoint }
            if next_probe < next { next = next_probe }
            if next_retain < next { next = next_retain }
            let wait_ms = next - time.now()
            let delay = if wait_ms < 10 { 10 } else if wait_ms > 200 { 200 } else { wait_ms }
            let _ = try { unix.poll_fds([], timeout: time.millis(delay)) }
          }
          if stopping {
            let deadline = time.monotonic()? + STOP_DEADLINE_NS
            while !runtime.accept_drained(worker_env.state_path)? {
              if time.monotonic()? >= deadline {
                eprint --flush r"""{"event":"stop_deadline_exceeded"}"""
                exit 1
              }
              let _ = try { unix.poll_fds([], timeout: 5ms) }
            }
            close_listener(worker_env.listener)
            while !runtime.request_workers_done(worker_env.state_path)? {
              if time.monotonic()? >= deadline {
                eprint --flush r"""{"event":"stop_deadline_exceeded"}"""
                exit 1
              }
              let _ = try { unix.poll_fds([], timeout: 5ms) }
            }
          }
        }
      }
    }
  }
  Ok(runtime.SCHEDULER_SLOT)
}

proc stop_workers(state_path: Path) -> Result[Unit, Error] {
  with state_file = fs.open_file(state_path)? {
    with state_map = fs.map_shared(state_file, runtime.STATE_BYTES)? { runtime.request_shutdown(state_map)? }
  }
  Ok(())
}

proc serve_all(worker_env: Env) [fs, net, process, time, io, error] -> Result[Unit, Error] {
  let slots = [slot for slot in range(runtime.WORKER_SLOTS)]
  let results = slots |> par-map(jobs: runtime.WORKER_SLOTS) { |slot|
    let outcome = if slot == runtime.SCHEDULER_SLOT { scheduler_worker(worker_env) } else { request_worker(slot, worker_env) }
    if outcome is Err(_) { stop_workers(worker_env.state_path)? }
    outcome?
  } |> collect()
  let _ = results
  Ok(())
}

proc close_listener(listener: Listener) [net, process, error] {
  if let tcp = listener.tcp {
    let _ = try { tcp.close() }
  }
  if listener.socket != null {
    let _ = unix.close_fd(listener.fd)
  }
}

proc drain_observations() [fs, time, io, process, error] {
  let environment = match config.environment() {
    Ok(value) => value
    Err(error) => { eprint f"stats: {error.message}"; exit 1 }
  }
  let directory = match config.data_directory(environment) {
    Ok(value) => value
    Err(error) => { eprint f"stats: {error.message}"; exit 2 }
  }
  let started = match time.monotonic() { Ok(value) => value, Err(_) => 0 }
  let locked = fs.lock(directory, nonblocking: true)
  if locked is Err(is WouldBlock) {
    eprint f"stats: STATS_DATA_DIR {directory.display()} is in use by another server"
    exit 2
  }
  let held = match locked {
    Ok(value) => value
    Err(_) => {
      eprint f"stats: STATS_DATA_DIR {directory.display()} is in use by another server"
      exit 2
    }
  }
  let elapsed = ((match time.monotonic() { Ok(value) => value, Err(_) => started }) - started + 500000) / 1000000
  let _ = held
  print --flush f"""{{"event":"observe_drained","ms":{elapsed},"stores":[]}}"""
  exit 0
}

proc main() [fs, env, net, process, time, io, error] {
  let environment = match config.environment() {
    Ok(value) => value
    Err(error) => { eprint f"stats: {error.message}"; exit 1 }
  }
  if args.len() > 0 and args[0] == "drain" { drain_observations() }

  let settings = match config.parse(environment) {
    Ok(value) => value
    Err(error) => { eprint f"stats: {error.message}"; exit 2 }
  }
  let locked = fs.lock(settings.data_dir, nonblocking: true)
  if locked is Err(is WouldBlock) {
    eprint f"stats: STATS_DATA_DIR {settings.data_dir.display()} is in use by another server"
    exit 2
  }
  let data_lock = match locked {
    Ok(value) => value
    Err(_) => {
      eprint f"stats: STATS_DATA_DIR {settings.data_dir.display()} is in use by another server"
      exit 2
    }
  }
  match schema.initialize(settings.database_path) {
    Ok(_) => {}
    Err(error) => {
      if "locked" in error.message.lower() or "busy" in error.message.lower() {
        eprint f"stats: STATS_DATA_DIR {settings.data_dir.display()} is in use by another server"
        exit 2
      }
      eprint f"stats: startup failed: {error.message}"
      exit 1
    }
  }
  let metrics_database = fp"{settings.database_path}.metrics/stats-infra.sqlite"
  match metrics.initialize(metrics_database) {
    Ok(_) => {}
    Err(error) => { eprint f"stats: startup failed: {error.message}"; exit 1 }
  }
  let state_path = settings.data_dir / ".stats-server-state"
  match runtime.create_state(state_path) {
    Ok(_) => {}
    Err(error) => { eprint f"stats: startup failed: {error.message}"; exit 1 }
  }
  let start_time_ms = time.now()
  let installation_version = schema.version_at(settings.database_path)
  let listener = match setup_listener(settings) {
    Ok(value) => value
    Err(error) => {
      match error {
        StartupError.ConfigProblem {..} => { eprint f"stats: {error.message}"; exit 2 }
        else => { eprint f"stats: {error.message}"; exit 1 }
      }
    }
  }
  defer {
    let _ = state_path.remove()
    if let socket = listener.socket {
      let _ = socket.remove()
    }
  }
  let script = module.path() ?? p"packages/xsh-server/server.xsh"
  let assets_dir = script.parent().parent() / "xsh-dashboard/assets"
  let worker_env = Env(config: settings, listener: listener, assets_dir: assets_dir, state_path: state_path, metrics_database: metrics_database, installation_version: installation_version, start_time_ms: start_time_ms)
  let release_json = if let release = settings.release { json.encode(release) ?? "null" } else { "null" }
  let commit_json = if let commit = settings.source_commit { json.encode(commit) ?? "null" } else { "null" }
  print --flush f"""{{"event":"startup_identity","release":{release_json},"sourceCommit":{commit_json},"node":"xsh","schemas":{{"installation":{installation_version},"applicationEvents":1,"observations":null}}}}"""
  let served = serve_all(worker_env)
  match served {
    Ok(_) => {
      let final_state = match state_path.read_bytes() { Ok(value) => value, Err(_) => bytes.zero(runtime.STATE_BYTES)? }
      if runtime.shutdown_requested(final_state) {
        print --flush r"""{"event":"stopped"}"""
      }
      exit 0
    }
    Err(error) => { eprint f"stats: server failed: {error.message}"; exit 1 }
  }
}
