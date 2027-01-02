use helper as h

const COMMIT = "0123456789abcdef0123456789abcdef01234567"
const TOKEN_FILE = "/tmp/stats-service-credential.json"
const LOG_FUNCTION = r"""log() { name=$1; shift; { printf '%s' "$name"; for arg; do printf ' [%s]' "$arg"; done; printf '\n'; } >> "$STUB_LOG"; }
"""

type ProductionResult = {code: Int, stderr: Str, calls: List[Str], leftovers: List[Str], packaged: List[Str]}

proc log_lines(path: Path) -> List[Str] {
  match path.read_lines() {
    Ok(lines) => lines
    Err(_) => []
  }
}

proc production_deploy(ctx, fail_marker: Str, fail_deploy: Str) -> ProductionResult {
  let directory = test.temp_dir(ctx, name: "native-production")?
  let tree = directory / "tree"
  let bin = directory / "bin"
  let iac_root = directory / "iac"
  let log = directory / "calls"
  for path in [tree / "deploy/native", tree / ".work/tmp", bin, iac_root / "bin"] {
    path.mkdir()?
  }
  for file in [
    "xsht-config.ini", "packages/xsh-server/server.xsh", "packages/xsh-server/README.md", "packages/xsh-server/tests/server_test.xsh",
    "packages/xsh-receiver/routes.xsh", "packages/xsh-receiver/routes_test.xsh", "packages/xsh-receiver/test_support.xsh",
    "packages/xsh-receiver/fixtures/seed.sqlite", "packages/xsh-observe/observe_store.xsh", "packages/xsh-dashboard/assets/app.js",
    "packages/xsh-dashboard/captures/hosts.json", "packages/xsh-statsctl/statsctl.xsh",
  ] {
    let path = tree / file
    path.parent().mkdir()?
    path.write("# content\n")?
  }
  h.copy_file(p"deploy/native/deploy.xsh", tree / "deploy/native/deploy.xsh")
  log.write("")?
  h.install_stub(bin, "git", LOG_FUNCTION + r"""case "$*" in
  "rev-parse --show-toplevel") printf '%s\n' "$STUB_ROOT" ;;
  "rev-parse HEAD") printf '%s\n' "$STUB_COMMIT" ;;
  "status --porcelain --untracked-files=no") ;;
  *) echo "unexpected git $*" >&2; exit 1 ;;
esac
""")
  h.install_stub(bin, "date", LOG_FUNCTION + "printf '%s\\n' \"$STUB_DATE\"\n")
  h.install_stub(bin, "xsh", LOG_FUNCTION + r"""log xsh "$@"
if [ -n "${STUB_FAIL_MARKER:-}" ]; then echo "simulated marker failure" >&2; exit "$STUB_FAIL_MARKER"; fi
""")
  h.install_stub(iac_root / "bin", "iac", LOG_FUNCTION + r"""log iac "$@"
case "$1" in
  package)
    out=; prev=; tree=
    for arg; do [ "$prev" = --out ] && out=$arg; [ "$prev" = --tree ] && tree=$arg; prev=$arg; done
    (cd "$tree" && find . -type f | LC_ALL=C sort) > "$STUB_LOG.tree"
    mkdir -p "$out" ;;
  deploy)
    if [ -n "${STUB_FAIL_DEPLOY:-}" ]; then echo "simulated deploy failure" >&2; exit "$STUB_FAIL_DEPLOY"; fi ;;
esac
""")
  let env: Record = {
    PATH: h.tool_path(bin),
    IAC_ROOT: iac_root.display(),
    STUB_ROOT: tree.display(),
    STUB_COMMIT: COMMIT,
    STUB_DATE: "2026-12-20T12:34:56Z",
    STUB_LOG: log.display(),
    STATS_DEPLOY_TOKEN_FILE: TOKEN_FILE,
    STUB_FAIL_MARKER: fail_marker,
    STUB_FAIL_DEPLOY: fail_deploy,
  }
  let result = h.run_script(ctx.xsh_bin, tree / "deploy/native/deploy.xsh", [], env, p".", b"")?
  let leftovers: List[Str] = collect {
    for entry in fs.children(tree / ".work/tmp")? {
      yield entry.name when entry.name.starts_with("native-release")
    }
  }
  return ProductionResult(
    code: result.code,
    stderr: result.stderr,
    calls: log_lines(log),
    leftovers: leftovers,
    packaged: log_lines(fp"{log.display()}.tree"),
  )
}

test production_deploy_records_one_marker_after_activation { |ctx|
  let outcome = production_deploy(ctx, "", "")
  assert outcome.code == 0, outcome.stderr
  assert outcome.packaged == [
    "./REVISION", "./packages/xsh-dashboard/assets/app.js", "./packages/xsh-observe/observe_store.xsh",
    "./packages/xsh-receiver/routes.xsh", "./packages/xsh-server/server.xsh", "./xsht-config.ini",
  ]
  assert outcome.stderr == ""
  assert outcome.leftovers.is_empty()
  assert outcome.calls.len() == 3
  assert rx"^iac \[package\] \[stats:production\] \[--tree\] .* \[--revision\] \[0123456789abcdef0123456789abcdef01234567\] \[--executable\] \[packages/xsh-server/server\.xsh\]$".matches(outcome.calls[0])
  assert rx"^iac \[deploy\] \[stats:production\] \[--artifact\] .* \[--yes\]$".matches(outcome.calls[1])
  assert outcome.calls[2] == f"xsh [packages/xsh-statsctl/statsctl.xsh] [--] [deploy] [mark] [--service] [stats] [--version] [stats-node-0123456789ab] [--message] [iac deploy 0123456789ab] [--marker-id] [production:threadripper:2026-12-20T12:34:56Z-01234567] [--token-file] [{TOKEN_FILE}]"
}

test marker_failure_is_loud_and_keeps_activation { |ctx|
  let outcome = production_deploy(ctx, "3", "")
  assert outcome.code == 3, outcome.stderr
  assert outcome.leftovers.is_empty()
  assert [line for line in outcome.calls if "iac [deploy] [stats:production]" in line].len() == 1
  assert [line for line in outcome.calls if "statsctl.xsh] [--] [deploy] [mark]" in line].len() == 1
  assert [line for line in outcome.calls if "iac [rollback]" in line].is_empty()
  assert rx"deploy: ERROR: marker for release stats-node-0123456789ab failed \(exit 3\); the healthy activation was left in place and was not rolled back".matches(outcome.stderr)
  assert rx"simulated marker failure".matches(outcome.stderr)
}

test failed_activation_records_no_marker { |ctx|
  let outcome = production_deploy(ctx, "", "1")
  assert outcome.code != 0
  assert outcome.leftovers.is_empty()
  assert [line for line in outcome.calls if "iac [deploy] [stats:production]" in line].len() == 1
  assert [line for line in outcome.calls if "statsctl.xsh] [--] [deploy] [mark]" in line].is_empty()
  assert rx"simulated deploy failure".matches(outcome.stderr)
}
