use batch
use delivery

pure sample(seq: Int) -> batch.Sample {
  batch.Sample(
    seq:, atMs: 0, monoMs: 0, unavailable: [], cpu: null, load: null, mem: null, uptimeMs: 1, cpuCount: null, disks: null, nets: null,
    psi: null, filesystems: null, block: null, gpu: null, power: null, services: null,
  )
}

pure seqs(queue: delivery.Queue) -> List[Int] { [entry.seq for entry in queue.samples] }

test a_full_queue_drops_its_oldest_sample {
  var queue = delivery.Queue(samples: [], limit: 3, dropped: 0)
  for seq in range(2) { queue = delivery.push(queue, sample(seq)) }
  assert delivery.batch_size(queue) == 2
  for seq in [2, 3, 4] { queue = delivery.push(queue, sample(seq)) }
  assert seqs(queue) == [2, 3, 4] and queue.dropped == 2 and delivery.batch_size(queue) == 16
  assert seqs(delivery.remove(queue, 2)) == [4]
}

test retries_double_to_a_minute_with_little_jitter {
  var waits = delivery.fresh(7)
  for base in [1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000] {
    let next = delivery.delay(waits, null)
    assert next.ms >= base and next.ms < base + 200 and next.ms <= 60000, f"{next.ms} after {base}"
    waits = next.after
  }
  assert delivery.fresh(waits.seed).next_ms == 1000
  assert delivery.fresh(0).seed > 0 and delivery.fresh(2147483646).seed > 0
}

test a_server_chooses_its_own_delay_within_bounds {
  let waits = delivery.fresh(7)
  assert delivery.delay(waits, 0).ms == 1000 and delivery.delay(waits, 7).ms == 7000
  assert delivery.delay(waits, 9223372036854775807).ms == 60000
  assert delivery.delay(waits, 7).after.next_ms == 2000
}

test statuses_decide_whether_samples_are_kept {
  let empty = b""
  assert delivery.status_failure(400, null, b"bad\x00 frame") == delivery.Permanent("server returned 400: bad frame")
  assert delivery.status_failure(413, null, empty) == delivery.Permanent("server returned 413")
  for status in [204, 410, 415, 200] { assert delivery.status_failure(status, null, empty) is delivery.Protocol(_), f"{status}" }
  for status in [401, 403] { assert delivery.status_failure(status, null, empty) is delivery.Credential(_), f"{status}" }
  for status in [302, 408, 500, 503] { assert delivery.status_failure(status, null, empty) is delivery.Retryable(_), f"{status}" }
  assert delivery.status_failure(429, "12", empty) == delivery.RateLimited(12)
  for text in ["", "soon", "-1", "99999999999999999999"] { assert delivery.status_failure(429, text, empty) == delivery.RateLimited(null), text }
}

test a_repeated_failure_is_printed_once_a_minute {
  let failure: delivery.Failure = .Retryable("network: refused")
  let first = delivery.note(delivery.QUIET, failure, 1000)
  assert first.line == "stats: upload failed: retryable: network: refused"
  let second = delivery.note(first.log, failure, 2000)
  assert second.line == null
  let third = delivery.note(second.log, failure, 61000)
  assert third.line == "stats: upload failed: retryable: network: refused (repeated 2 times)"
  assert delivery.note(third.log, .Credential("server returned 401"), 61001).line == "stats: upload failed: credential rejected: server returned 401"
}
