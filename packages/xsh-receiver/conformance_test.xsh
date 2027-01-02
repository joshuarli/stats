##! The receiver's codec against the language-neutral corpus in fixtures/v2.
use frame_error
use wire

type SourceSeq = {seq: Str}
type BatchCase = {name: Str, source: Str, frame: Str, samples: List[Str]}
type MalformedCase = {name: Str, code: Str, hex: Str}
type AckRejection = {seq: Str, code: wire.RejectionCode}
type AckCounts = {accepted: Int, duplicates: Int, rejected: List[AckRejection]}
type AckCase = {name: Str, frame: Str? = null, ack: AckCounts? = null}

const CORPUS = p"fixtures/v2"

pure failure_code(failure: Error) -> Str {
  match failure {
    frame_error.FrameError.InvalidFrame {..} => "invalid_frame"
    frame_error.FrameError.UnknownVersion {..} => "unknown_version"
    frame_error.FrameError.InvalidBatch {..} => "invalid_batch"
    else => "invalid_frame"
  }
}

pure from_hex(text: Str) -> Result[Bytes, Error] {
  let digits = "0123456789abcdef"
  let values: List[Int] = collect {
    for index in range(text.byte_len() / 2) {
      yield (digits.find(text[index * 2..index * 2 + 1]) ?? -1) * 16 + (digits.find(text[index * 2 + 1..index * 2 + 2]) ?? -1)
    }
  }
  bytes.from_ints(values)
}

test golden_frames_decode_to_their_semantic_sources {
  let manifest = json.read(CORPUS / "manifest.json")?.require(Map[Any])?
  let cases = manifest.get("batches")?.require(List[BatchCase])?
  assert cases.len() >= 30
  for case in cases {
    let source = json.read(CORPUS / case.source)?.require(Map[Any])?
    let samples = source.get("samples")?.require(List[Any])?
    for name in [case.frame, case.frame.replace(".stb2", with: ".absolute.stb2")] {
      let batch = wire.decode((CORPUS / name).read_bytes()?)?
      assert batch.host_id == source.get("hostId")?.require(Str)?, name
      assert batch.boot_id == source.get("bootId")?.require(Str)?, name
      assert batch.samples.len() == samples.len() and samples.len() == case.samples.len(), name
      for {index, value} in batch.samples |> enumerate() {
        assert value.seq == samples[index].require(SourceSeq)?.seq, name
        if case.samples[index] == "accept" {
          guard let sample = value.sample else { fail f"{name}[{index}] was rejected" }
          assert json.decode(sample.payload)? == samples[index], f"{name}[{index}]"
        } else {
          assert value.sample == null, f"{name}[{index}] was accepted"
        }
      }
    }
  }
}

test malformed_frames_are_rejected_whole_with_the_corpus_code {
  let corpus = json.read(CORPUS / "malformed.json")?.require(Map[Any])?
  let cases = corpus.get("cases")?.require(List[MalformedCase])?
  assert cases.len() >= 60
  for case in cases {
    match wire.decode(from_hex(case.hex)?) {
      Ok(_) => test.fail(f"{case.name} was accepted")?
      Err(failure) => assert failure_code(failure) == case.code, case.name
    }
  }
}

test acknowledgments_reproduce_the_golden_frames {
  let corpus = json.read(CORPUS / "acks.json")?.require(Map[Any])?
  let cases = corpus.get("cases")?.require(List[AckCase])?
  var checked = 0
  for case in cases {
    guard let counts = case.ack else { continue }
    guard let frame = case.frame else { continue }
    let rejected = [wire.Rejection(seq: item.seq, code: item.code) for item in counts.rejected]
    assert wire.ack(counts.accepted, counts.duplicates, rejected)? == (CORPUS / frame).read_bytes()?, case.name
    checked += 1
  }
  assert checked >= 6
}
