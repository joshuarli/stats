##! Serial loopback listener for a bounded fixture run.
use receiver

## Opens a disposable listener on an ephemeral IPv4 loopback port.
export proc open() -> Result[TcpListener, Error] {
  net.listen("127.0.0.1", 0)
}

## Serves count requests serially before the deadline and closes the listener returned by open.
export proc serve(socket: TcpListener, database: Path, gateway_secret: Str, now_ms: Int, count: Int, deadline: Duration, projects: Str? = null) -> Result[Unit, Error] {
  defer socket.close()
  fail "listener must bind 127.0.0.1" when socket.host != "127.0.0.1"
  fail "request count must be positive" when count <= 0
  within deadline {
    for _ in range(count) {
      let connection = socket.accept()?
      defer connection.close()
      receiver.serve(connection, database, gateway_secret, now_ms, projects)
    }
  }?
}
