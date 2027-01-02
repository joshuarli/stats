##! Repository task entry point, replacing the Makefile.

use execute
use fixtures
use project
use step

type Options = {
  target: Str,
  key: Str?,
  name: Str,
  ssh: Str,
  profile: Str,
  agent_arch: Str,
  release: Str,
  stuff: Str,
  stats_domain: Str,
  stats_url: Str,
  secrets_file: Str,
  native_deploy: Str,
}

const TARGETS = [
  "work-ready", "node-ready", "native-test", "fixtures", "fixtures-write",
  "agent-test", "agent-build", "agent-build-macos", "add-host", "add-host-check",
  "cloudflare-test", "dashboard-test", "lint", "stats-deploy-check", "stats-deploy",
  "stats-rollback", "deploy", "deploy-hosts", "push-hosts", "deploy-host",
  "rollback-host", "observer-deploy", "recovery-deploy", "smoke-deployed",
  "node-e2e", "release", "build-statsctl", "publish-producer",
  "publish-producer-crate", "release-artifacts", "test-ci", "test", "check",
  "clean",
]

const VALUE_FLAGS = [
  "--key", "--name", "--ssh", "--profile", "--agent-arch", "--release",
  "--stuff", "--stats-domain", "--stats-url", "--secrets-file", "--native-deploy",
]

let script = process.script_path()?
let tasks_path = script.resolve()?
let root = tasks_path.parent()
let tmp = root / ".work/tmp"
let xsh = match process.which("xsh") {
  Ok(found) => found.display()
  Err(_) => "xsh"
}

proc print_targets() {
  print "targets:"
  print "  work-ready           prepare the git exclude and .work/tmp"
  print "  node-ready           require the pinned Node and pnpm versions"
  print "  fixtures             validate the fixture corpus and cross-language constants"
  print "  fixtures-write       re-encode golden frames and revalidate fixtures"
  print "  agent-test           run cargo test --all-targets in agent/"
  print "  agent-build          build static Linux binaries [--agent-arch ARCH]..."
  print "  agent-build-macos    build the macOS release agent"
  print "  native-test          run the deploy/native Node tests"
  print "  add-host             provision one host [--name LABEL] [--ssh HOST|local] [--profile PROFILE]"
  print "  add-host-check       check that --name is present"
  print "  cloudflare-test      typecheck and test the Node receiver"
  print "  dashboard-test       build the dashboard and run its Playwright suite"
  print "  lint                 run type-aware Oxlint"
  print "  stats-deploy-check   check the guest release configuration and health"
  print "  stats-deploy         deploy the Node receiver to stats:production"
  print "  stats-rollback       roll back the receiver [--release RELEASE]"
  print "  deploy               run checks, deploy the receiver and push hosts"
  print "  deploy-hosts         test, build and push every host in deploy/hosts.json"
  print "  push-hosts           push the host agent to every host in deploy/hosts.json"
  print "  deploy-host          test, build and deploy one host [--key KEY]"
  print "  rollback-host        roll back one host [--key KEY]"
  print "  observer-deploy      deploy the observer"
  print "  recovery-deploy      deploy the recovery watchdog"
  print "  smoke-deployed       run the read-only deployed smoke check"
  print "  node-e2e             run the Node end-to-end suite"
  print "  release              build the release agent"
  print "  build-statsctl       build the Node statsctl bundle"
  print "  publish-producer     publish the npm producer package [--stuff TOOL]"
  print "  publish-producer-crate publish the Rust producer crate [--stuff TOOL]"
  print "  release-artifacts    build all release artifacts"
  print "  test-ci              run the CI test suites"
  print "  test                 run test-ci and dashboard-test"
  print "  check                run every test, lint and release gate"
  print "  clean                remove local Cargo and release build output"
}

pure optional_option(values: Map[Str], flag: Str) -> Str? {
  if flag in values { values.get(flag) ?? null } else { null }
}

proc option_value(values: Map[Str], flag: Str, env_name: Str, fallback: Str) -> Str {
  if flag in values {
    return values.get(flag) ?? fallback
  }
  match env.get(env_name) {
    Ok(found) => found
    Err(_) => fallback
  }
}

proc parse_options(argv: List[Str]) -> Result[Options, Str] {
  let target = argv[0]
  if target not in TARGETS { return Err(f"unknown target: {target}") }
  var values: Map[Str] = {}
  var index = 1
  while index < argv.len() {
    let word = argv[index]
    if !word.starts_with("--") { return Err(f"unexpected argument: {word}") }
    let equals = word.find("=") ?? -1
    let name = if equals > 0 { word.byte_slice(0, equals) } else { word }
    if name not in VALUE_FLAGS { return Err(f"unknown option: {name}") }
    var value = ""
    if equals > 0 {
      value = word.byte_slice(equals + 1, length: word.byte_len() - equals - 1)
    } else {
      if index + 1 >= argv.len() { return Err(f"missing value for {name}") }
      value = argv[index + 1]
      index += 1
    }
    values = values.set(name, value)
    index += 1
  }
  let key = optional_option(values, "--key")
  let name = option_value(values, "--name", "NAME", "")
  let ssh = option_value(values, "--ssh", "SSH", "local")
  let profile = option_value(values, "--profile", "PROFILE", "")
  let agent_arch = option_value(values, "--agent-arch", "AGENT_ARCH", "")
  let release = option_value(values, "--release", "RELEASE", "")
  let stuff = option_value(values, "--stuff", "STUFF", "stuff")
  let stats_domain = option_value(values, "--stats-domain", "STATS_DOMAIN", "stats.17166969.xyz")
  let stats_url = option_value(values, "--stats-url", "STATS_URL", f"https://{stats_domain}")
  let secrets_file = option_value(values, "--secrets-file", "SECRETS_FILE", "")
  let native_deploy = option_value(values, "--native-deploy", "NATIVE_DEPLOY", "deploy/native/deploy.xsh")
  Ok(Options(target:, key:, name:, ssh:, profile:, agent_arch:, release:, stuff:, stats_domain:, stats_url:, secrets_file:, native_deploy:))
}

if args.is_empty() {
  print_targets()
  exit 0
}
let opts = match parse_options(args) {
  Ok(parsed) => parsed
  Err(message) => {
    eprint $message
    eprint "usage: xsh tasks.xsh -- TARGET [OPTIONS...]"
    exit 2
  }
}
e"STATS_DOMAIN" = opts.stats_domain
e"STATS_URL" = opts.stats_url

proc run_plain(argv: List[Str], cwd: Path) -> Result[Int, Error] {
  execute.status(process.command_argv(argv[0], argv, cwd: cwd))
}

proc run_tmp(argv: List[Str], cwd: Path) -> Result[Int, Error] {
  execute.status(process.command_argv(argv[0], argv, cwd: cwd, env: {TMPDIR: tmp.display()}))
}

proc run_xsh_plain(script: Path, extra: List[Str], cwd: Path) -> Result[Int, Error] {
  var argv = [xsh, script.display(), "--"]
  if !extra.is_empty() { argv += extra }
  execute.status(process.command_argv(xsh, argv, cwd: cwd))
}

proc target_work_ready() -> Result[Int, Error] {
  let exclude_result = process.capture(process.command_argv("git", ["git", "rev-parse", "--git-path", "info/exclude"], cwd: root))?
  if !exclude_result.status.ok { return Ok(exclude_result.status.shell_code()?) }
  let exclude_text = exclude_result.stdout.decode_lossy().trim_end()
  let exclude = if exclude_text.starts_with("/") { Path(exclude_text) } else { root / exclude_text }
  exclude.parent().mkdir(parents: true)?
  let current = if exclude.exists()? { exclude.read_text()? } else { "" }
  if !(".work/" in current.lines()) {
    exclude.write(current + "\n.work/\n")?
  }
  let ignored = run_plain(["git", "check-ignore", "-q", ".work/tmp"], root)?
  if ignored != 0 { return Ok(ignored) }
  tmp.mkdir(parents: true)?
  Ok(0)
}

proc target_node_ready() -> Result[Int, Error] {
  let node_version = match process.capture(process.command_argv("node", ["node", "--version"], cwd: root)) {
    Ok(result) => if result.status.ok { result.stdout.decode_lossy().trim_end() } else { "" }
    Err(_) => ""
  }
  let pinned_node = (root / ".node-version").read_text()?.trim_end()
  if node_version != "v" + pinned_node {
    eprint "use the Node version in .node-version"
    return Ok(1)
  }
  let pnpm_version = match process.capture(process.command_argv("pnpm", ["pnpm", "--version"], cwd: root)) {
    Ok(result) => if result.status.ok { result.stdout.decode_lossy().trim_end() } else { "" }
    Err(_) => ""
  }
  let package = json.read(root / "package.json")?.require(Map[Any])?
  let manager = package.get("packageManager")?.require(Str)?
  let expected_pnpm = manager.split("@")[1]
  if pnpm_version != expected_pnpm {
    eprint "use the pnpm version in package.json"
    return Ok(1)
  }
  Ok(0)
}

proc target_fixtures() -> Result[Int, Error] {
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  fixtures.check_and_report(root)
}

proc target_fixtures_write() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  let cargo = execute.status(process.command_argv("cargo", ["cargo", "test", "--test", "conformance", "the_encoder_reproduces_every_golden_frame_from_its_semantic_source"], cwd: root / "agent", env: {TMPDIR: tmp.display(), STATS_WRITE_FIXTURES: "1"}))?
  if cargo != 0 { return Ok(cargo) }
  let node = execute.status(process.command_argv("node", ["node", "--experimental-strip-types", "--test", "test/ingest/acks.test.ts"], cwd: root / "cloudflare", env: {TMPDIR: tmp.display(), STATS_WRITE_FIXTURES: "1"}))?
  if node != 0 { return Ok(node) }
  fixtures.check_and_report(root)
}

proc target_agent_test() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  run_tmp(["cargo", "test", "--all-targets"], root / "agent")
}

proc build_agent_script(archs: List[Str]) -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  var argv = [xsh, (root / "agent/scripts/build-static.xsh").display(), "--"]
  if !archs.is_empty() { argv += archs }
  execute.status(process.command_argv(xsh, argv, cwd: root, env: {TMPDIR: tmp.display()}))
}

proc target_agent_build() -> Result[Int, Error] {
  let archs = if opts.agent_arch == "" { [] } else { opts.agent_arch.fields() }
  build_agent_script(archs)
}

proc target_agent_build_macos() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  run_tmp(["cargo", "build", "--release"], root / "agent")
}

proc target_native_test() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  let files = (root / "deploy/native").glob("*.test.mts")?
  var argv = ["node", "--experimental-strip-types", "--test"]
  for file in files { argv += [file.relative_to(root).display()] }
  run_tmp(argv, root)
}

proc target_cloudflare_test() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  let typecheck = run_tmp(["pnpm", "--filter", "@stats/telemetry", "typecheck"], root)?
  if typecheck != 0 { return Ok(typecheck) }
  run_tmp(["pnpm", "--filter", "@stats/telemetry", "test"], root)
}

proc target_dashboard_test() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let listed = process.capture(process.command_argv("git", ["git", "ls-files", "*.png"], cwd: root))?
  let pngs = listed.stdout.decode_lossy()
  if listed.status.ok and pngs.trim() != "" {
    eprint "PNG files must not be tracked; use webp"
    io.write_stderr(pngs)?
    io.flush_stderr()?
    return Ok(1)
  }
  let build = run_tmp(["pnpm", "--filter", "@stats/telemetry", "build"], root)?
  if build != 0 { return Ok(build) }
  run_tmp(["pnpm", "--filter", "@stats/telemetry", "test:ui"], root)
}

proc target_lint() -> Result[Int, Error] {
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  run_plain(["pnpm", "--filter", "@stats/telemetry", "lint"], root)
}

proc native_deploy_script() -> Path {
  if opts.native_deploy.starts_with("/") { Path(opts.native_deploy) } else { root / opts.native_deploy }
}

proc target_stats_deploy_check() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  run_xsh_plain(native_deploy_script(), ["--check"], root)
}

proc target_stats_deploy() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  run_xsh_plain(native_deploy_script(), [], root)
}

proc target_stats_rollback() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  var extra = ["--rollback"]
  if opts.release != "" { extra += [opts.release] }
  run_xsh_plain(native_deploy_script(), extra, root)
}

proc target_observer_deploy() -> Result[Int, Error] {
  run_xsh_plain(root / "deploy/observer/deploy.xsh", [], root)
}

proc target_recovery_deploy() -> Result[Int, Error] {
  run_xsh_plain(root / "deploy/native/recovery-deploy.xsh", [], root)
}

proc target_smoke_deployed() -> Result[Int, Error] {
  run_xsh_plain(root / "deploy/deployed-smoke.xsh", [], root)
}

proc target_node_e2e() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  run_tmp(["pnpm", "run", "test:node-e2e"], root / "cloudflare")
}

proc target_release() -> Result[Int, Error] {
  target_agent_build()
}

proc target_build_statsctl() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  let built = run_xsh_plain(root / "scripts/build-statsctl.xsh", [], root)?
  if built != 0 { return Ok(built) }
  let cargo_toml = root / "agent/Cargo.toml"
  let version = if cargo_toml.exists()? { project.cargo_version(cargo_toml.read_text()?) ?? "" } else { "" }
  let source = root / "dist" / f"statsctl-{version}.mjs"
  let destination = root / "dist/statsctl.mjs"
  let _ = source.copy(to: destination, overwrite: true)
  Ok(0)
}

proc total_producer_version() -> Str {
  let package = json.read(root / "packages/producer/package.json")?.require(Map[Any])?
  package.get("version")?.require(Str)?
}

proc target_publish_producer() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  let pack_dir = tmp / "producer-pack"
  pack_dir.mkdir(parents: true)?
  let packed = run_plain(["pnpm", "pack", "--pack-destination", pack_dir.display()], root / "packages/producer")?
  if packed != 0 { return Ok(packed) }
  let tarball = pack_dir / f"stats-producer-{total_producer_version()}.tgz"
  run_plain([opts.stuff, "publish", "npm", "--tarball", tarball.display()], root)
}

proc target_publish_producer_crate() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  run_plain([opts.stuff, "publish", "cargo", "-p", "stats-producer", "--registry", "mycrates"], root)
}

proc target_release_artifacts() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  let dist = root / "dist"
  dist.mkdir(parents: true)?
  let host = system.uname()?
  if host.sysname == "Darwin" {
    let code = run_xsh_plain(root / "agent/scripts/build-release.xsh", [], root)?
    if code != 0 { return Ok(code) }
  } else if host.sysname == "Linux" {
    let code = run_xsh_plain(root / "agent/scripts/build-static.xsh", [], root)?
    if code != 0 { return Ok(code) }
  } else {
    eprint "unsupported platform for agent release build"
    return Ok(1)
  }
  let built = target_build_statsctl()?
  if built != 0 { return Ok(built) }
  match (root / "install.sh").copy(to: dist / "install.sh", overwrite: true) {
    Ok(_) => {}
    Err(error) => {
      eprint $error.message
      return Ok(1)
    }
  }
  let agent_dist = root / "agent/dist"
  if agent_dist.exists()? {
    for file in agent_dist.glob("stats-*")? {
      let _ = file.copy(to: dist / file.name(), overwrite: true)
    }
    let agent_sums = agent_dist / "SHA256SUMS"
    if agent_sums.exists()? {
      let _ = agent_sums.copy(to: dist / "SHA256SUMS.agent", overwrite: true)
    }
  }
  var sums_bytes = b""
  for candidate in [dist / "SHA256SUMS.agent", dist / "SHA256SUMS.statsctl"] {
    if candidate.exists()? {
      sums_bytes = bytes.concat([sums_bytes, candidate.read_bytes()?])
    }
  }
  (dist / "SHA256SUMS").write(sums_bytes)?
  run_plain(["ls", "-lh", "dist/"], root)
}

proc target_push_hosts() -> Result[Int, Error] {
  let manifest = json.read(root / "deploy/hosts.json")?.require(Map[Any])?
  let hosts_value = manifest.get("hosts") ?? null
  var hosts: List[Str] = []
  if hosts_value is Map[Any] {
    let map = hosts_value.require(Map[Any])?
    for {key, value} in map { hosts += [key] }
  }
  if hosts.is_empty() {
    eprint "no hosts in deploy/hosts.json"
    return Ok(1)
  }
  for host in hosts {
    let code = run_xsh_plain(root / "deploy/deploy-host.xsh", [host], root)?
    if code != 0 { return Ok(code) }
  }
  Ok(0)
}

proc require_key(target: Str) -> Result[Str, Int] {
  let key = opts.key
  if key == null or key == "" {
    eprint f"usage: xsh tasks.xsh -- {target} --key KEY"
    return Err(2)
  }
  Ok(key ?? "")
}

proc target_deploy_host() -> Result[Int, Error] {
  let key = match require_key("deploy-host") {
    Ok(found) => found
    Err(code) => { return Ok(code) }
  }
  let tested = target_agent_test()?
  if tested != 0 { return Ok(tested) }
  let built = target_agent_build()?
  if built != 0 { return Ok(built) }
  run_xsh_plain(root / "deploy/deploy-host.xsh", [key], root)
}

proc target_rollback_host() -> Result[Int, Error] {
  let key = match require_key("rollback-host") {
    Ok(found) => found
    Err(code) => { return Ok(code) }
  }
  run_xsh_plain(root / "deploy/deploy-host.xsh", [key, "--rollback"], root)
}

proc add_host_usage() {
  eprint "usage: xsh tasks.xsh -- add-host --name LABEL [--ssh USER@HOST|local] [--profile persistent|economical|ephemeral]"
}

proc target_add_host_check() -> Result[Int, Error] {
  if opts.name == "" {
    add_host_usage()
    return Ok(2)
  }
  Ok(0)
}

proc target_add_host() -> Result[Int, Error] {
  let checked = target_add_host_check()?
  if checked != 0 { return Ok(checked) }
  var system_text = ""
  if opts.ssh == "local" {
    let host = system.uname()?
    system_text = f"{host.sysname} {host.machine}"
  } else {
    let ssh_opts_text = (env.get("SSH_OPTS") ?? null) ?? "-o BatchMode=yes -o ConnectTimeout=10"
    let extra = process.argv_words(ssh_opts_text)?
    var argv = ["ssh"]
    argv += extra
    argv += ["--", opts.ssh, "uname", "-sm"]
    let result = match process.capture(process.command_argv("ssh", argv, cwd: root)) {
      Ok(found) => found
      Err(error) => {
        eprint $error.message
        return Ok(1)
      }
    }
    if !result.status.ok {
      io.write_stderr(result.stderr.decode_lossy())?
      io.flush_stderr()?
      return Ok(result.status.shell_code()?)
    }
    system_text = result.stdout.decode_lossy().trim()
  }
  if system_text.starts_with("Darwin ") {
    let code = target_agent_build_macos()?
    if code != 0 { return Ok(code) }
  } else if system_text == "Linux x86_64" or system_text == "Linux aarch64" {
    let arch = system_text.byte_slice(6, length: system_text.byte_len() - 6)
    let code = build_agent_script([arch])?
    if code != 0 { return Ok(code) }
  } else {
    eprint f"add-host: {opts.ssh} reported '{system_text}'; expected macOS, or Linux on x86_64 or aarch64"
    return Ok(1)
  }
  var extra = [opts.name, opts.ssh]
  if opts.profile != "" { extra += [opts.profile] }
  run_xsh_plain(root / "deploy/add-host.xsh", extra, root)
}

proc run_step(label: Str, command: List[Str]) -> Result[Int, Error] {
  var argv = [label]
  argv += command
  step.execute(root, argv)
}

proc target_deploy() -> Result[Int, Error] {
  let work = target_work_ready()?
  if work != 0 { return Ok(work) }
  let ready = target_node_ready()?
  if ready != 0 { return Ok(ready) }
  let checked = target_stats_deploy_check()?
  if checked != 0 { return Ok(checked) }
  let steps = [
    {label: "fixtures", target: "fixtures"},
    {label: "receiver tests", target: "cloudflare-test"},
    {label: "dashboard tests", target: "dashboard-test"},
    {label: "agent tests", target: "agent-test"},
    {label: "agent build", target: "agent-build"},
  ]
  for item in steps {
    let code = run_step(item.label, [xsh, tasks_path.display(), "--", item.target])?
    if code != 0 { return Ok(code) }
  }
  let deployed = target_stats_deploy()?
  if deployed != 0 { return Ok(deployed) }
  target_push_hosts()
}

proc target_deploy_hosts() -> Result[Int, Error] {
  let tested = target_agent_test()?
  if tested != 0 { return Ok(tested) }
  let built = target_agent_build()?
  if built != 0 { return Ok(built) }
  target_push_hosts()
}

proc target_test_ci() -> Result[Int, Error] {
  for name in ["fixtures", "agent-test", "cloudflare-test", "node-e2e"] {
    let code = match name {
      "fixtures" => target_fixtures()?
      "agent-test" => target_agent_test()?
      "cloudflare-test" => target_cloudflare_test()?
      else => target_node_e2e()?
    }
    if code != 0 { return Ok(code) }
  }
  Ok(0)
}

proc target_test() -> Result[Int, Error] {
  let ci = target_test_ci()?
  if ci != 0 { return Ok(ci) }
  target_dashboard_test()
}

proc target_check() -> Result[Int, Error] {
  for name in ["fixtures", "agent-test", "release", "native-test", "cloudflare-test", "node-e2e", "dashboard-test", "lint"] {
    let code = match name {
      "fixtures" => target_fixtures()?
      "agent-test" => target_agent_test()?
      "release" => target_release()?
      "native-test" => target_native_test()?
      "cloudflare-test" => target_cloudflare_test()?
      "node-e2e" => target_node_e2e()?
      "dashboard-test" => target_dashboard_test()?
      else => target_lint()?
    }
    if code != 0 { return Ok(code) }
  }
  Ok(0)
}

proc target_clean() -> Result[Int, Error] {
  let agent_path = root / "agent"
  if (agent_path.kind() ?? "missing") == "symlink" {
    eprint "xsh tasks.xsh -- clean: ./agent must be a local directory"
    return Ok(1)
  }
  for item in [
    {path: "agent/target", display: "./agent/target"},
    {path: "agent/dist", display: "./agent/dist"},
    {path: "dist", display: "./dist"},
  ] {
    let artifact = root / item.path
    let kind = artifact.kind() ?? "missing"
    if kind == "symlink" or (kind != "missing" and kind != "dir") {
      eprint f"xsh tasks.xsh -- clean: {item.display} must be a local build directory"
      return Ok(1)
    }
  }
  for item in ["agent/target", "agent/dist", "dist"] {
    (root / item).remove()?
  }
  Ok(0)
}

let code = match opts.target {
  "work-ready" => target_work_ready()?
  "node-ready" => target_node_ready()?
  "native-test" => target_native_test()?
  "fixtures" => target_fixtures()?
  "fixtures-write" => target_fixtures_write()?
  "agent-test" => target_agent_test()?
  "agent-build" => target_agent_build()?
  "agent-build-macos" => target_agent_build_macos()?
  "add-host" => target_add_host()?
  "add-host-check" => target_add_host_check()?
  "cloudflare-test" => target_cloudflare_test()?
  "dashboard-test" => target_dashboard_test()?
  "lint" => target_lint()?
  "stats-deploy-check" => target_stats_deploy_check()?
  "stats-deploy" => target_stats_deploy()?
  "stats-rollback" => target_stats_rollback()?
  "deploy" => target_deploy()?
  "deploy-hosts" => target_deploy_hosts()?
  "push-hosts" => target_push_hosts()?
  "deploy-host" => target_deploy_host()?
  "rollback-host" => target_rollback_host()?
  "observer-deploy" => target_observer_deploy()?
  "recovery-deploy" => target_recovery_deploy()?
  "smoke-deployed" => target_smoke_deployed()?
  "node-e2e" => target_node_e2e()?
  "release" => target_release()?
  "build-statsctl" => target_build_statsctl()?
  "publish-producer" => target_publish_producer()?
  "publish-producer-crate" => target_publish_producer_crate()?
  "release-artifacts" => target_release_artifacts()?
  "test-ci" => target_test_ci()?
  "test" => target_test()?
  "check" => target_check()?
  else => target_clean()?
}
exit code
