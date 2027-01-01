##! Serve one bounded synthetic receiver request for the contention coordinator.
use fixture
use node_control
use receiver

proc main() {
  guard let database_text = e"STATS_CONTENTION_DATABASE" else { fail "missing contention database" }
  guard let port_text = e"STATS_CONTENTION_PORT" else { fail "missing contention coordinator port" }
  let database = fp"{database_text}"
  let coordinator_port = port_text as Int
  node_control.validate(database)
  let control = net.connect("127.0.0.1", coordinator_port, timeout: 5s)?
  let listener = net.listen("127.0.0.1", 0)?
  control.send(bytes.from_text(f"{listener.port}\n"), timeout: 5s)
  let connection = listener.accept(timeout: 10s)?
  control.send(b"R", timeout: 5s)
  assert control.recv(1, timeout: 10s)? == b"G"
  receiver.serve(connection, database, "synthetic-gateway", fixture.NOW)
  connection.close()
  listener.close()
  control.close()
}
