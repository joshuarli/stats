##! TCP status-only observer probe for a caller-owned loopback fixture.

## The probe retains the incumbent's reachability verdict.
export type TcpResult = {ok: Bool}

## Check only an explicit numeric IPv4 loopback address and port. The deadline
## must be positive and no greater than ten seconds; invalid inputs fail closed.
export proc check(host: Str, port: Int, timeout = 10s) [net, error] -> Result[TcpResult, Error] {
  return Ok(TcpResult(false)) when host != "127.0.0.1" or port < 1 or port > 65535 or timeout <= 0s or timeout > 10s
  let connected = net.connect(host, port, timeout:)
  return Ok(TcpResult(false)) when connected is Err(_)
  let socket = connected?
  socket.close()
  TcpResult(true)
}
