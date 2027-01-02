##! STC1 host history frame decoding and rejection tests.
##! Fixture frames were encoded once with the reference TypeScript encodeHistory from captures.
use history_decode

proc package_dir() -> Path {
  let here = module.path()?.parent() ?? p"packages/xsh-dashboard"
  here.parent()
}

test every_capture_frame_decodes {
  let pkg = package_dir()
  for capture in ["lisa", "m1-max", "sentry", "threadripper"] {
    let meta = json.decode(fp"{pkg}/../../cloudflare/test/ui/captures/{capture}/capture.json".read_text()?)?.require(Map[Any])?
    let host_id = (meta.get("hostId") ?? null).require(Str)?
    for range in ["1h", "24h", "7d"] {
      for kind in ["host", "fleet"] {
        let frame = fp"{pkg}/fixtures/frames/{capture}/{range}-{kind}.stc1".read_bytes()?
        let bundle = history_decode.decode_bundle(frame)?
        assert bundle.hostId == host_id
        let summary = bundle.histories.get("summary")?
        assert summary.kind == "summary"
        assert summary.table.rows == summary.table.times.len()
        assert bundle.histories.get("disks")?.kind == "disks"
        assert bundle.histories.get("nets")?.kind == "nets"
        assert bundle.histories.get("filesystems")?.kind == "filesystems"
        if kind == "host" { assert bundle.histories.get("block")?.kind == "block" }
      }
    }
  }
}

test malformed_frames_are_rejected {
  let pkg = package_dir()
  let frame = fp"{pkg}/fixtures/frames/lisa/1h-host.stc1".read_bytes()?
  let _ = history_decode.decode_bundle(frame)?
  assert history_decode.decode_bundle(frame[..frame.len() - 1]) is Err(_)
  assert history_decode.decode_bundle(bytes.concat([b"XTC1", frame[4..]])) is Err(_)
  assert history_decode.decode_bundle(bytes.concat([frame[..4], bytes.from_ints([2, 0])?, frame[6..]])) is Err(_)
  assert history_decode.decode_bundle(bytes.concat([frame[..6], bytes.from_ints([1, 0])?, frame[8..]])) is Err(_)
  assert history_decode.decode_bundle(bytes.concat([frame, b"\0"])) is Err(_)
  assert history_decode.decode_bundle(bytes.from_ints([0, 1, 2])?) is Err(_)
}
