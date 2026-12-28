use cpu_batch

proc fixture() -> Result[cpu_batch.Batch, Error] {
  json.read(p"../../fixtures/v2/sources/minimal.json")?.require_exact(cpu_batch.Batch)
}

test corpus_matches_rust_goldens {
  for name in ["minimal", "out-of-order-within-batch", "partial-acceptance"] {
    let batch = json.read(fp"../../fixtures/v2/sources/{name}.json")?.require_exact(cpu_batch.Batch)?
    let frame = fp"../../fixtures/v2/frames/{name}.stb2"
    let absolute = fp"../../fixtures/v2/frames/{name}.absolute.stb2"
    assert cpu_batch.encode(batch)? == frame.read_bytes()?, name
    assert cpu_batch.encode(batch, delta: false)? == absolute.read_bytes()?, name
  }
}

test identical_counters_delta_and_absolute {
  let batch = fixture()?
  let sample = batch.samples[0]
  let two = cpu_batch.Batch(hostId: batch.hostId, bootId: batch.bootId, samples: [sample, sample])
  let frame = p"../../fixtures/v2/frames/minimal.stb2".read_bytes()?
  let prefix = bytes.concat([frame[..38], b"\x02", frame[39..]])
  let expected = bytes.concat([prefix, frame[39..55], b"\x07\x00\x00\x00\x00\x00\x00"])
  assert cpu_batch.encode(two)? == expected
  assert cpu_batch.encode(two, delta: false)? == bytes.concat([prefix, frame[39..]])
}

test rejects_invalid_inputs {
  let batch = fixture()?
  assert cpu_batch.encode(cpu_batch.Batch(hostId: "h_123", bootId: batch.bootId, samples: batch.samples)) is Err(_)
  assert cpu_batch.encode(cpu_batch.Batch(hostId: batch.hostId + "\n", bootId: batch.bootId, samples: batch.samples)) is Err(_)
  assert cpu_batch.encode(cpu_batch.Batch(hostId: batch.hostId, bootId: "bad", samples: batch.samples)) is Err(_)
  assert cpu_batch.encode(cpu_batch.Batch(hostId: batch.hostId, bootId: batch.bootId, samples: [])) is Err(_)
  let excessive = [batch.samples[0] for _ in range(17)]
  assert cpu_batch.encode(cpu_batch.Batch(hostId: batch.hostId, bootId: batch.bootId, samples: excessive)) is Err(_)
  let sample = batch.samples[0]
  let invalid = cpu_batch.Sample(seq: "18446744073709551616", atMs: sample.atMs, monoMs: sample.monoMs, cpu: sample.cpu, cpuCount: null)
  assert cpu_batch.encode(cpu_batch.Batch(hostId: batch.hostId, bootId: batch.bootId, samples: [invalid])) is Err(_)
  let invalid_count = cpu_batch.Sample(seq: sample.seq, atMs: sample.atMs, monoMs: sample.monoMs, cpu: sample.cpu, cpuCount: 4294967296)
  assert cpu_batch.encode(cpu_batch.Batch(hostId: batch.hostId, bootId: batch.bootId, samples: [invalid_count])) is Err(_)
  let extra = json.decode("{\"hostId\":\"h_0123456789abcdef0123456789abcdef\",\"bootId\":\"3f2a9c1e-8b7d-4c6a-9e5f-1a2b3c4d5e6f\",\"samples\":[],\"system\":{}}")?
  assert extra.require_exact(cpu_batch.Batch) is Err(_)
}

test typescript_vectors_cover_delta_reset_shape_and_u64 {
  let batch = fixture()?
  let first = batch.samples[0]
  let cpu = first.cpu
  let increase = cpu_batch.Cpu(user: "1000001", system: "2000002", idle: cpu.idle, iowait: cpu.iowait, steal: cpu.steal, total: "93100003")
  let reset = cpu_batch.Cpu(user: "1", system: cpu.system, idle: cpu.idle, iowait: cpu.iowait, steal: cpu.steal, total: cpu.total)
  let shape = cpu_batch.Cpu(user: cpu.user, system: cpu.system, idle: cpu.idle, iowait: null, steal: cpu.steal, total: cpu.total)
  let large = cpu_batch.Cpu(user: cpu.user, system: cpu.system, idle: cpu.idle, iowait: cpu.iowait, steal: cpu.steal, total: "18446744073709551615")
  let inputs = [increase, reset, shape, large]
  let expected = [
    "5354423202000123456789abcdef0123456789abcdef3f2a9c1e8b7d4c6a9e5f1a2b3c4d5e6f02a0f73680c0b3ac993480d293ad03010003c0843d80897a8095f52aa08d0600e0afb22ca0f73680c0b3ac993480d293ad03010007010200000003",
    "5354423202000123456789abcdef0123456789abcdef3f2a9c1e8b7d4c6a9e5f1a2b3c4d5e6f02a0f73680c0b3ac993480d293ad03010003c0843d80897a8095f52aa08d0600e0afb22ca0f73680c0b3ac993480d293ad030100030180897a8095f52aa08d0600e0afb22c",
    "5354423202000123456789abcdef0123456789abcdef3f2a9c1e8b7d4c6a9e5f1a2b3c4d5e6f02a0f73680c0b3ac993480d293ad03010003c0843d80897a8095f52aa08d0600e0afb22ca0f73680c0b3ac993480d293ad03010002c0843d80897a8095f52a00e0afb22c",
    "5354423202000123456789abcdef0123456789abcdef3f2a9c1e8b7d4c6a9e5f1a2b3c4d5e6f02a0f73680c0b3ac993480d293ad03010003c0843d80897a8095f52aa08d0600e0afb22cffffffffffffffffff0180c0b3ac993480d293ad0301000700000000009fd0cdd3ffffffffff01",
  ]
  for i in range(inputs.len()) {
    let seq = if i == 3 { "18446744073709551615" } else { first.seq }
    let second = cpu_batch.Sample(seq:, atMs: first.atMs, monoMs: first.monoMs, cpu: inputs[i], cpuCount: null)
    let both = cpu_batch.Batch(hostId: batch.hostId, bootId: batch.bootId, samples: [first, second])
    assert cpu_batch.encode(both)?.hex() == expected[i], f"vector {i}"
  }
}
