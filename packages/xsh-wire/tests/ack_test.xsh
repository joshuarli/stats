use ack

type SourceRejection = {seq: Str, code: Str}
type SourceAck = {accepted: Int, duplicates: Int, rejected: List[SourceRejection]}
type Case = {name: Str, sent: List[Str], ack: SourceAck?, frame: Str?, hex: Str?, error: Str?}
type Corpus = {cases: List[Case]}

pure nibble(n: Int) -> Int {
  if n <= 57 { n - 48 } else { n - 87 }
}

pure unhex(s: Str) -> Result[Bytes, Error] {
  let data = bytes.from_text(s)
  var out: List[Int] = []
  for i in range(data.len() / 2) {
    let a = bytes.unpack_le(data, 1, offset: i * 2)?
    let b = bytes.unpack_le(data, 1, offset: i * 2 + 1)?
    out += [nibble(a) * 16 + nibble(b)]
  }
  bytes.from_ints(out)
}

pure source_ack(source: SourceAck) -> Result[ack.Ack, Error] {
  var rejected: List[ack.Rejection] = []
  for r in source.rejected {
    fail "unknown fixture rejection code" if r.code != "invalid_sample" and r.code != "too_old" and r.code != "conflict"
    let code: ack.RejectionCode = if r.code == "invalid_sample" { .InvalidSample } else if r.code == "too_old" { .TooOld } else { .Conflict }
    rejected += [ack.Rejection(seq: r.seq, code:)]
  }
  Ok(ack.Ack(accepted: source.accepted, duplicates: source.duplicates, rejected:))
}

test acknowledgment_corpus {
  let root = p"../../fixtures/v2"
  let corpus = json.read(root / "acks.json")?.require(Corpus)?
  for case in corpus.cases {
    if case.frame != null and case.ack != null {
      let data = (root / case.frame).read_bytes()?
      let expected = source_ack(case.ack)?
      assert ack.encode(expected)? == data, case.name
      assert ack.decode(data, case.sent)? == expected, case.name
    } else if case.hex != null and case.error != null {
      match ack.decode(unhex(case.hex)?, case.sent) {
        Ok(_) => test.fail(f"{case.name} was accepted")?
        Err(error) => assert error.message == case.error, f"{case.name}: {error.message}"
      }
    } else { test.fail(f"incomplete case {case.name}")? }
  }
}
