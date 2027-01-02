use config
use dispatch
use http

proc header(lines: List[Str]) -> Map[Str] {
  var values: Map[Str] = {}
  for line in lines {
    let index = line.find(":")
    if let at = index {
      values[line[..at].lower()] = line[at + 1..].trim()
    }
  }
  values
}

proc request(method: Str, path: Str, lines: List[Str] = [], body: Bytes = b"") -> http.Request {
  let pieces = path.split("?")
  let query = if pieces.len() > 1 { pieces[1..].join("?") } else { null }
  http.Request(method: method, target: path, path: pieces[0], query: query, origin: "http://localhost", headers: header(lines), body: body, too_large: false)
}

proc context(assets_dir: Path) -> dispatch.Context {
  dispatch.Context(
    database: assets_dir / "missing.sqlite", metrics_database: assets_dir / "missing.metrics.sqlite",
    assets_dir: assets_dir, state_path: assets_dir / "missing.state",
    auth: config.Auth(kind: .Tailscale, secret: ""), loopback: true, transport: "tcp",
    now_ms: 1793510460000, release: "test-release", source_commit: null,
    start_time_ms: 1793510460000, installation_version: 16,
  )
}

proc status_of(response: http.Response, name: Str) -> Str? {
  for item in response.headers {
    if item.name.lower() == name.lower() { return item.value }
  }
  null
}

test static_assets_negotiate_etag_and_refuse_escapes {
  with parent = fs.tempdir_in(p".work/tmp")? {
    with assets_root = fs.tempdir_in(p".work/tmp")? {
      let assets = assets_root.host_path()?
      let secret = parent.host_path()? / "secret.txt"
      secret.write("do not serve")
      let root = assets_root
      let source = "export const table = [\"row-1\",\"row-2\",\"row-3\"];\n"
      root.write(p"app.js", source)?
      root.write(p"image.webp", bytes.from_ints([1, 2, 3, 4, 5])?)?
      root.write(p"llms.txt", "# stats\n")?
      let escape = assets / "escape.txt"
      escape.symlink(to: secret)?
      let ctx = context(assets)
      let login = ["Tailscale-User-Login: owner@example.com"]
      let denied = dispatch.handle(request("GET", "/assets/app.js"), ctx)?
      assert denied.status == 401
      let script = dispatch.handle(request("GET", "/assets/app.js", login), ctx)?
      assert script.status == 200
      assert script.media == "text/javascript; charset=utf-8"
      assert script.body == bytes.from_text(source)
      assert status_of(script, "Cache-Control") == "private, max-age=31536000, immutable"
      assert status_of(script, "Vary") == "Accept-Encoding"
      assert status_of(script, "ETag") != null
      assert status_of(script, "Content-Security-Policy") != null
      let etag = status_of(script, "ETag") ?? ""
      let cached = dispatch.handle(request("GET", "/assets/app.js", [@login, "Accept-Encoding: gzip"]), ctx)?
      assert cached.status == 200
      assert status_of(cached, "Content-Encoding") == "gzip"
      let plain = compression.decompress(cached.body, .Gzip, max_bytes: 1048576)?
      assert plain == bytes.from_text(source)
      let unchanged = dispatch.handle(request("GET", "/assets/app.js", [@login, f"If-None-Match: {etag}"]), ctx)?
      assert unchanged.status == 304 and unchanged.body.is_empty()
      assert status_of(unchanged, "ETag") == etag
      assert status_of(unchanged, "Vary") == "Accept-Encoding"
      let image = dispatch.handle(request("GET", "/assets/image.webp", [@login, "Accept-Encoding: gzip"]), ctx)?
      assert image.status == 200 and !(image.headers |> any { .name.lower() == "content-encoding" })
      let llms = dispatch.handle(request("GET", "/llms.txt", login), ctx)?
      assert llms.status == 200 and status_of(llms, "Cache-Control") == "no-store"
      for path in ["/assets/missing.js", "/assets/escape.txt", "/assets/../secret.txt", "/assets/%2e%2e/secret.txt"] {
        let reply = dispatch.handle(request("GET", path, login), ctx)?
        assert reply.status == 404, path
        assert status_of(reply, "Cache-Control") == "no-store"
      }
      assert dispatch.handle(request("POST", "/assets/app.js"), ctx)?.status == 405
      assert dispatch.handle(request("GET", "/", login), ctx)?.status == 501
      assert dispatch.handle(request("GET", "/host/h_0123456789abcdef0123456789abcdef", login), ctx)?.status == 501
    }
  }
}
