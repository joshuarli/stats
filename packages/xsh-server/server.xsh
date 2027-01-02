##! Production Stats server: HTTP listener, worker pool, scheduler and shutdown.
use config
use dispatch
use http
use metrics_store
use observations
use schedule
use schema
use worker_state

const SOCKET_PROBE_TIMEOUT = 100ms
const ACCEPT_TIMEOUT = 200ms
# Workers queue for SQLite's single writer.
const WRITE_WAIT = 5s
const STOP_DEADLINE_NS = 9000000000
# A connection occupies a worker, so one that sends nothing is dropped quickly.
const FIRST_BYTE_DEADLINE_NS = 500000000
const HEAD_DEADLINE_NS = 2000000000
const REQUEST_DEADLINE_NS = 5000000000
const IMPORT_DEADLINE_NS = 60000000000

type Listener = {
  tcp: TcpListener?, fd: Int, socket: Path?, loopback: Bool, transport: Str,
}
type Env = {config: config.Config, listener: Listener, assets_dir: Path, subject: worker_state.Subject}
type Connections = {db: SqliteDb, metrics_db: SqliteDb}
type VersionRow = {version: Int}
## A configuration problem exits 2; any other startup failure exits 1.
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

proc create_database(path: Path) -> Result[SqliteDb, Error] {
  let db = sqlite.open(path, mode: .Create, busy_timeout: WRITE_WAIT)?
  let journal = db.query("PRAGMA journal_mode = WAL")?
  fail "SQLite could not enable WAL" unless journal.rows[0][0] == "wal"
  let _ = db.execute("PRAGMA synchronous = FULL")?
  Ok(db)
}

proc open_database(path: Path) -> Result[SqliteDb, Error] {
  let db = sqlite.open(path, mode: .ReadWrite, busy_timeout: WRITE_WAIT)?
  let _ = db.execute("PRAGMA synchronous = FULL")?
  Ok(db)
}

proc read_request(wire: http.Wire, started: Int, context: dispatch.Context) -> Result[http.Request, Error] {
  let pending = http.read_head(wire, started + FIRST_BYTE_DEADLINE_NS, started + HEAD_DEADLINE_NS)?
  let limit = dispatch.body_limit(pending.request, context)
  http.read_body(wire, pending, limit, started + (if limit > http.MAX_BODY { IMPORT_DEADLINE_NS } else { REQUEST_DEADLINE_NS }))
}

proc serve_connection(wire: http.Wire, started: Int, worker_env: Env, connections: Connections) -> Result[Int, Error] {
  let context = dispatch.Context(
    db: connections.db, metrics_db: connections.metrics_db, subject: worker_env.subject, assets_dir: worker_env.assets_dir,
    auth: worker_env.config.auth, loopback: worker_env.listener.loopback, transport: worker_env.listener.transport,
    now_ms: time.now(), release: worker_env.config.release,
  )
  let request = match read_request(wire, started, context) {
    Ok(value) => value
    Err(_) => {
      http.write_response(wire, dispatch.framing_error()?, "GET")?
      http.discard(wire, started + REQUEST_DEADLINE_NS)?
      return Ok(0)
    }
  }
  let response = dispatch.handle(request, context)?
  http.write_response(wire, response, request.method)?
  if request.too_large { http.discard(wire, started + REQUEST_DEADLINE_NS)? }
  Ok(if request.method == "HEAD" { 0 } else { response.body.len() })
}

proc serve_tcp(connection: TcpConnection, slot: Int, worker_env: Env, connections: Connections, state_map: SharedMap) {
  let started = match time.monotonic() { Ok(value) => value, Err(_) => 0 }
  let _ = worker_state.worker_active(state_map, slot, true)
  defer { let _ = worker_state.worker_active(state_map, slot, false) }
  let wire = http.Wire(tcp: connection, fd: -1)
  let delivered = match serve_connection(wire, started, worker_env, connections) {
    Ok(value) => value
    Err(problem) => { eprint --flush f"""{{"event":"connection_failed","message":{json.encode(problem.message) ?? "null"}}}"""; 0 }
  }
  let _ = match connection.close() { Ok(_) => 0, Err(_) => 0 }
  let _ = worker_state.worker_finish(state_map, slot, delivered)
}

proc serve_unix(descriptor: Int, slot: Int, worker_env: Env, connections: Connections, state_map: SharedMap) {
  defer { let _ = unix.close_fd(descriptor) }
  let started = match time.monotonic() { Ok(value) => value, Err(_) => 0 }
  let _ = worker_state.worker_active(state_map, slot, true)
  defer { let _ = worker_state.worker_active(state_map, slot, false) }
  let wire = http.Wire(tcp: null, fd: descriptor)
  let delivered = match serve_connection(wire, started, worker_env, connections) {
    Ok(value) => value
    Err(problem) => { eprint --flush f"""{{"event":"connection_failed","message":{json.encode(problem.message) ?? "null"}}}"""; 0 }
  }
  let _ = worker_state.worker_finish(state_map, slot, delivered)
}

proc request_worker(slot: Int, worker_env: Env) -> Result[Int, Error] {
  with state_file = fs.open_file(worker_env.subject.state_path)? {
    with state_map = fs.map_shared(state_file, worker_state.STATE_BYTES)? {
      defer { let _ = worker_state.mark_done(state_map, slot) }
      with db = open_database(worker_env.subject.database)? { with metrics_db = open_database(worker_env.subject.metrics_database)? {
        let connections = Connections(db:, metrics_db:)
        while true {
          if worker_state.shutdown_flag(state_map)? { break }
          if let tcp = worker_env.listener.tcp {
            match tcp.accept(timeout: ACCEPT_TIMEOUT) {
              Ok(connection) => { serve_tcp(connection, slot, worker_env, connections, state_map) }
              Err(_) => { if worker_state.shutdown_flag(state_map)? { break } }
            }
          } else {
            match unix.accept_stream(worker_env.listener.fd, ACCEPT_TIMEOUT) {
              Ok(descriptor) => { serve_unix(descriptor, slot, worker_env, connections, state_map) }
              Err(_) => { if worker_state.shutdown_flag(state_map)? { break } }
            }
          }
        }
      } }
    }
  }
  Ok(slot)
}

proc scheduler_worker(worker_env: Env) -> Result[Int, Error] {
  match unix.signal_setup(["TERM", "INT"]) {
    Ok(_) => {}
    Err(error) => { return Err(error) }
  }
  if let socket = worker_env.listener.socket {
    print --flush f"""{{"event":"listening","socket":{json.encode(socket.display()) ?? "\"\""}}}"""
  } else if let tcp = worker_env.listener.tcp {
    print --flush f"""{{"event":"listening","host":{json.encode(tcp.host) ?? "\"\""},"port":{tcp.port}}}"""
  }
  with state_file = fs.open_file(worker_env.subject.state_path)? {
    with state_map = fs.map_shared(state_file, worker_state.STATE_BYTES)? {
      defer { let _ = worker_state.mark_done(state_map, worker_state.SCHEDULER_SLOT) }
      with db = open_database(worker_env.subject.database)? {
        with metrics_db = open_database(worker_env.subject.metrics_database)? {
          var plan = schedule.start(time.now())
          while !worker_state.shutdown_flag(state_map)? {
            let signals = unix.take_signals()?
            if !signals.is_empty() {
              let label = if signals[0] in ["TERM", "INT"] { f"SIG{signals[0]}" } else { signals[0] }
              worker_state.request_shutdown(state_map)?
              print --flush f"""{{"event":"stopping","signal":{json.encode(label) ?? "null"}}}"""
              break
            }
            plan = schedule.run_due(db, metrics_db, worker_env.subject, state_map, plan, time.now())
            let wait_ms = schedule.next_at(plan) - time.now()
            let delay = if wait_ms < 10 { 10 } else if wait_ms > 200 { 200 } else { wait_ms }
            let _ = try { unix.poll_fds([], timeout: time.millis(delay)) }
          }
          stop_listening(worker_env)?
        }
      }
    }
  }
  Ok(worker_state.SCHEDULER_SLOT)
}

proc await_workers(state_path: Path, deadline: Int, ready: proc(path: Path) -> Result[Bool, Error]) -> Result[Unit, Error] {
  while !ready(state_path)? {
    if time.monotonic()? >= deadline {
      eprint --flush r"""{"event":"stop_deadline_exceeded"}"""
      exit 1
    }
    let _ = try { unix.poll_fds([], timeout: 5ms) }
  }
}

proc stop_listening(worker_env: Env) -> Result[Unit, Error] {
  let deadline = time.monotonic()? + STOP_DEADLINE_NS
  await_workers(worker_env.subject.state_path, deadline, worker_state.accept_drained)?
  close_listener(worker_env.listener)
  await_workers(worker_env.subject.state_path, deadline, worker_state.request_workers_done)?
}

proc stop_workers(state_path: Path) -> Result[Unit, Error] {
  with state_file = fs.open_file(state_path)? {
    with state_map = fs.map_shared(state_file, worker_state.STATE_BYTES)? { worker_state.request_shutdown(state_map)? }
  }
  Ok(())
}

proc serve_all(worker_env: Env) -> Result[Unit, Error] {
  let slots = [slot for slot in range(worker_state.WORKER_SLOTS)]
  let results = slots |> par-map(jobs: worker_state.WORKER_SLOTS) { |slot|
    let outcome = if slot == worker_state.SCHEDULER_SLOT { scheduler_worker(worker_env) } else { request_worker(slot, worker_env) }
    if outcome is Err(_) { stop_workers(worker_env.subject.state_path)? }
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

proc drain_observations() -> Int {
  let environment = match config.environment() {
    Ok(value) => value
    Err(error) => { eprint f"stats: {error.message}"; return 1 }
  }
  let directory = match config.data_directory(environment) {
    Ok(value) => value
    Err(error) => { eprint f"stats: {error.message}"; return 2 }
  }
  let started = time.monotonic() ?? 0
  let _held = match fs.lock(directory, nonblocking: true) {
    Ok(value) => value
    Err(_) => {
      eprint f"stats: STATS_DATA_DIR {directory.display()} is in use by another server"
      return 2
    }
  }
  let drained = match observations.drain(observations.directory(config.database_file(directory)), time.now()) {
    Ok(value) => value
    Err(problem) => { eprint f"stats: drain failed: {problem.message}"; return 1 }
  }
  let elapsed = ((time.monotonic() ?? started) - started + 500000) / 1000000
  print --flush f"""{{"event":"observe_drained","ms":{elapsed},"stores":{json.encode(drained) ?? "[]"}}}"""
  0
}

proc prepare_storage(database: Path, metrics_database: Path, observe_dir: Path, state_path: Path) -> Result[Int, Error] {
  metrics_database.parent().mkdir(parents: true)?
  with metrics_db = create_database(metrics_database)? { metrics_store.initialize(metrics_db)? }?
  observations.prepare(observe_dir)?
  worker_state.create_state(state_path)?
  with db = create_database(database)? {
    schema.initialize(db)?
    sqlite.rows(db, "SELECT version FROM schema_version")?.require(List[VersionRow])?[0].version
  }
}

proc main(...arguments: List[Str]) {
  let environment = match config.environment() {
    Ok(value) => value
    Err(error) => { eprint f"stats: {error.message}"; exit 1 }
  }
  if arguments.len() > 0 and arguments[0] == "drain" { exit drain_observations() }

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
  let metrics_database = fp"{settings.database_path}.metrics/stats-infra.sqlite"
  let observe_dir = observations.directory(settings.database_path)
  let state_path = settings.data_dir / ".stats-server-state"
  let installation_version = match prepare_storage(settings.database_path, metrics_database, observe_dir, state_path) {
    Ok(value) => value
    Err(error) => {
      if "locked" in error.message.lower() or "busy" in error.message.lower() {
        eprint f"stats: STATS_DATA_DIR {settings.data_dir.display()} is in use by another server"
        exit 2
      }
      eprint f"stats: startup failed: {error.message}"
      exit 1
    }
  }
  let identity = {release: settings.release, sourceCommit: settings.source_commit, node: "xsh", schemas: {installation: installation_version, applicationEvents: 1, observations: null}}
  let subject = worker_state.Subject(state_path:, database: settings.database_path, metrics_database:, observe_dir:, identity:, start_time_ms: time.now())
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
  let worker_env = Env(config: settings, listener:, assets_dir:, subject:)
  print --flush f"""{{"event":"startup_identity",{(json.encode(identity) ?? "{}")[1..]}"""
  let served = serve_all(worker_env)
  match served {
    Ok(_) => {
      let final_state = match state_path.read_bytes() { Ok(value) => value, Err(_) => bytes.zero(worker_state.STATE_BYTES)? }
      if worker_state.shutdown_requested(final_state) {
        print --flush r"""{"event":"stopped"}"""
      }
      exit 0
    }
    Err(error) => { eprint f"stats: server failed: {error.message}"; exit 1 }
  }
}
