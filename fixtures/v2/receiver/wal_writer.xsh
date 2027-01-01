use fixture
use node_control
use storage
use wire

cli main(database: Path, ready_port: Int) {
  node_control.validate(database)
  with anchor = sqlite.open(database, mode: .ReadOnly)? {
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
    assert wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)? == b"STA2\x02\x01\x00\x00"
    let ready = net.connect("127.0.0.1", ready_port, timeout: 5s)?
    ready.send(b"R", timeout: 5s)
    let _ = ready.recv(1, timeout: 30s)?
    ready.close()
  }
}
