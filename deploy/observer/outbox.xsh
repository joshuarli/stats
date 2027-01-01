##! Read the local observer outbox.
use outbox_state

cli main(dir: Path) {
  print (json.encode(outbox_state.reconstruct(dir)?)?)
}
