use schema
use support

const HOSTS = [
  "h_0123456789abcdef0123456789abcdef",
  "h_1123456789abcdef0123456789abcdef",
  "h_2123456789abcdef0123456789abcdef",
  "h_3123456789abcdef0123456789abcdef",
]
const TOKENS = [
  "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa0",
  "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1",
  "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa2",
  "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa3",
]

pure percentile(sorted: List[Float], percent: Int) -> Float {
  let n = sorted.len()
  return 0.0 when n == 0
  let raw = (percent * n + 99) / 100 - 1
  let index = if raw < 0 { 0 } else if raw >= n { n - 1 } else { raw }
  sorted[index]
}

proc seed_hosts(directory: Path) -> Result[Unit, Error] {
  let database = directory / "stats.sqlite"
  let _ = schema.initialize(database)?
  with db = sqlite.open(database, mode: .ReadWrite)? {
    for i in range(HOSTS.len()) {
      let token_hash = hash.sha256(bytes.from_text(TOKENS[i])).hex()
      let _ = db.execute("INSERT OR IGNORE INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)", [HOSTS[i], f"bench-{i}", token_hash, 1793510000000])?
      let _ = db.execute("INSERT OR IGNORE INTO host_history_versions (host_id, version) VALUES (?, 1)", [HOSTS[i]])?
    }
  }
  Ok(())
}

proc main() [fs, env, net, process, time, io, error] {
  with root = fs.tempdir_in(p".work/tmp")? {
    let directory = root.host_path()?
    let _ = seed_hosts(directory)?
    let timed = support.start_tcp_timed(directory)?
    let started = timed.started
    defer { let _ = started.child.cancel(signal: "KILL", kill_after: 0ms) }
    let port = started.port
    let login = [f"Tailscale-User-Login: {support.LOGIN}"]
    let history_runs = [0, 1, 2, 3] |> par-map(jobs: 4) { |client|
      var times: List[Float] = []
      for _ in range(25) {
        let begin = time.monotonic()?
        let reply = support.request_tcp(port, support.http_request("GET", f"/api/v1/hosts/{HOSTS[client]}/history?range=1h", login, b""))?
        assert reply.status == 200
        times += [(time.monotonic()? - begin).float() / 1000000.0]
      }
      times
    } |> collect()
    var history_times: List[Float] = []
    for group in history_runs { history_times += group }
    let now = time.now()
    let ingest_runs = [0, 1, 2, 3] |> par-map(jobs: 4) { |client|
      var times: List[Float] = []
      for index in range(6) {
        let frame = support.frame_for(HOSTS[client], now + index, mono_ms: 900000000 + index * 15000, seq: 900000 + index)?
        let lines = [f"Authorization: Bearer {TOKENS[client]}", "Content-Type: application/vnd.stats.ingest.v2"]
        let begin = time.monotonic()?
        let reply = support.request_tcp(port, support.http_request("POST", "/ingest/v2/batches", lines, frame))?
        assert reply.status == 200
        times += [(time.monotonic()? - begin).float() / 1000000.0]
      }
      times
    } |> collect()
    var ingest_times: List[Float] = []
    for group in ingest_runs { ingest_times += group }
    let rss_text = run.capture --text ps -o rss= -p f"{started.child.pid}"
    assert rss_text.status.ok
    let rss_bytes = (rss_text.stdout.trim().parse_int() ?? 0) * 1024
    let history_sorted = history_times |> sort()
    let ingest_sorted = ingest_times |> sort()
    let history_p50 = percentile(history_sorted, 50)
    let history_p95 = percentile(history_sorted, 95)
    let ingest_p50 = percentile(ingest_sorted, 50)
    let ingest_p95 = percentile(ingest_sorted, 95)
    assert support.stop(started, "SIGTERM")? == 0
    print f"""{{"startup_ms":{timed.startup_ms.format(precision: 1)},"rss_bytes":{rss_bytes},"history_samples":{history_times.len()},"history_p50_ms":{history_p50.format(precision: 3)},"history_p95_ms":{history_p95.format(precision: 3)},"ingest_samples":{ingest_times.len()},"ingest_p50_ms":{ingest_p50.format(precision: 3)},"ingest_p95_ms":{ingest_p95.format(precision: 3)}}}"""
  }
}
