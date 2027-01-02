use helper as h

const CURL_STUB = r"""out=; hdr=; fmt=; method=GET; auth=; ctype=; data=; connect=; max=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -D) hdr=$2; shift 2 ;;
    -w) fmt=$2; shift 2 ;;
    -X) method=$2; shift 2 ;;
    -H)
      case "$2" in
        Authorization:*) auth=$2 ;;
        Content-Type:*) ctype=$2 ;;
      esac
      shift 2 ;;
    --data|--data-binary) data=$2; shift 2 ;;
    --connect-timeout) connect=$2; shift 2 ;;
    --max-time) max=$2; shift 2 ;;
    -*) shift ;;
    *) url=$1; shift ;;
  esac
done
[ "$connect" = 5 ] && [ "$max" -gt 0 ] && [ "$max" -le 10 ] || exit 90
body=; status=; type=
case "$url" in
  */health)
    printf 'content-type: application/json\r\ncontent-security-policy: default-src '"'"'self'"'"'; frame-ancestors '"'"'none'"'"'\r\nx-frame-options: DENY\r\nx-content-type-options: nosniff\r\ncache-control: no-store\r\n' > "$hdr"
    body='{"status":"ok","service":"stats","checks":{}}'
    status=200
    ;;
  */ingest/v1/batches)
    body='{"error":{"code":"gone"}}'
    status=410
    ;;
  */ingest/v2/batches)
    case "$method" in
      GET) body='{"error":{"code":"invalid_request"}}'; status=405 ;;
      *)
        if [ "$ctype" != "${ctype#*json}" ]; then
          body='{"error":{"code":"invalid_request"}}'; status=415
        elif [ -z "$auth" ]; then
          body='{"error":{"code":"unauthorized"}}'; status=401
        else
          file=
          case "$data" in @*) file=${data#@} ;; esac
          version=
          [ -z "$file" ] || version=$(tail -c +5 "$file" | head -c 1 | od -An -tu1 | tr -d ' ')
          if [ "$version" = 1 ]; then
            body='{"error":{"code":"unknown_version"}}'; status=400
          else
            body='{"error":{"code":"unauthorized"}}'; status=401
          fi
        fi
        ;;
    esac
    ;;
  */api/v1/hosts)
    body='{"hosts":[]}'
    status=200
    ;;
  */assets/*)
    if [ "$STUB_DASHBOARD_BROKEN" = yes ]; then
      status=404
    else
      case "$url" in
        *.css) type='text/css; charset=utf-8' ;;
        *) type='text/javascript; charset=utf-8' ;;
      esac
      body='served'
      status=200
    fi
    ;;
  */)
    if [ "$STUB_DASHBOARD_BROKEN" = yes ]; then
      body='<html><head><script type="module" src="/assets/missing.js"></script></head></html>'
    else
      body='<html><head><script type="module" src="/assets/app.js"></script><link rel="stylesheet" href="/assets/styles.css"></head></html>'
    fi
    status=200
    ;;
esac
[ -z "$out" ] || printf '%s' "$body" > "$out"
[ -z "$fmt" ] || { case "$fmt" in *content_type*) printf '%s %s\n' "$status" "$type" ;; *) printf '%s\n' "$status" ;; esac; }
"""

type SmokeWorkspace = {tree: Path, bin: Path, tmp: Path}

proc smoke_workspace(ctx, name: Str) -> SmokeWorkspace {
  let directory = test.temp_dir(ctx, name: name)?
  let tree = directory / "tree"
  let bin = directory / "bin"
  let tmp = tree / ".work/tmp"
  for path in [tree / "deploy", bin, tmp] {
    path.mkdir()?
  }
  h.copy_file(p"deploy/deployed-smoke.xsh", tree / "deploy/deployed-smoke.xsh")
  h.copy_file(p"fixtures/v2/frames/minimal.stb2", tree / "fixtures/v2/frames/minimal.stb2")
  for asset in ["app.js", "styles.css"] {
    let local = tree / "packages/xsh-dashboard/assets" / asset
    local.parent().mkdir()?
    local.write("served")?
  }
  h.install_stub(bin, "curl", CURL_STUB)
  h.install_stub(bin, "sleep", "exit 0\n")
  h.install_stub(bin, "date", "n=$(cat \"$STUB_STATE/clock\" 2>/dev/null || echo 0); n=$((n + 10)); echo \"$n\" > \"$STUB_STATE/clock\"; echo \"$n\"\n")
  (directory / "state").mkdir()?
  return {tree: tree, bin: bin, tmp: tmp}
}

test smoke_reports_dashboard_assets_when_served { |ctx|
  let ws = smoke_workspace(ctx, "smoke-ok")
  let env: Record = {
    PATH: h.tool_path(ws.bin),
    TMPDIR: ws.tmp.display(),
    STUB_STATE: (ws.tree.parent() / "state").display(),
    STUB_DASHBOARD_BROKEN: "",
    STATS_URL: "https://stats.example",
  }
  let result = h.run_script(ctx.xsh_bin, ws.tree / "deploy/deployed-smoke.xsh", [], env, p".", b"")?
  assert result.code == 0, result.stderr
  assert rx"dashboard entry assets".matches(result.stdout)
  let leftovers: List[Str] = collect { for entry in fs.children(ws.tmp)? { yield entry.name } }
  assert leftovers.is_empty()
}

test smoke_fails_when_a_served_asset_differs_from_the_checkout { |ctx|
  let ws = smoke_workspace(ctx, "smoke-stale")
  (ws.tree / "packages/xsh-dashboard/assets/styles.css").write("newer")?
  let env: Record = {
    PATH: h.tool_path(ws.bin),
    TMPDIR: ws.tmp.display(),
    STUB_STATE: (ws.tree.parent() / "state").display(),
    STUB_DASHBOARD_BROKEN: "",
    STATS_URL: "https://stats.example",
  }
  let result = h.run_script(ctx.xsh_bin, ws.tree / "deploy/deployed-smoke.xsh", [], env, p".", b"")?
  assert result.code == 1
  assert "https://stats.example/assets/styles.css differs from this checkout" in result.stderr, result.stderr
}

test smoke_fails_when_entry_page_references_missing_asset { |ctx|
  let ws = smoke_workspace(ctx, "smoke-broken")
  let env: Record = {
    PATH: h.tool_path(ws.bin),
    TMPDIR: ws.tmp.display(),
    STUB_STATE: (ws.tree.parent() / "state").display(),
    STUB_DASHBOARD_BROKEN: "yes",
    STATS_URL: "https://stats.example",
  }
  let result = h.run_script(ctx.xsh_bin, ws.tree / "deploy/deployed-smoke.xsh", [], env, p".", b"")?
  assert result.code != 0
  assert rx"did not serve the assets its entry page references".matches(result.stderr)
  let leftovers: List[Str] = collect { for entry in fs.children(ws.tmp)? { yield entry.name } }
  assert leftovers.is_empty()
}

test smoke_fails_when_http_peer_accepts_but_never_answers { |ctx|
  let ws = smoke_workspace(ctx, "smoke-hang")
  h.install_stub(ws.bin, "curl", "exec /usr/bin/curl \"$@\"\n")
  let listener = net.listen("127.0.0.1", 0)?
  let origin = f"http://127.0.0.1:{listener.port}"
  let env: Record = {
    PATH: h.tool_path(ws.bin),
    TMPDIR: ws.tmp.display(),
    STUB_STATE: (ws.tree.parent() / "state").display(),
    STATS_URL: origin,
  }
  let xsh = process.which("xsh")?
  let plan = process.command_argv(xsh, [xsh.display(), (ws.tree / "deploy/deployed-smoke.xsh").display()], env: env, stdin: b"")
  let child = spawn plan?
  var reaped = false
  defer { if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) } }
  let connection = listener.accept(timeout: 30s)?
  guard let result = process.wait_timeout([child], 20s)? else { fail "smoke did not exit" }
  reaped = true
  connection.close()
  listener.close()
  let finished = result
  let description = if finished.status.signaled() { "signaled" } else { f"exit {finished.status.exit_code()?}" }
  assert finished.status.exited_with(1), description
  let leftovers: List[Str] = collect { for entry in fs.children(ws.tmp)? { yield entry.name } }
  assert leftovers.is_empty()
}
