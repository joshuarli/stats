use helper as h

type InstallOutcome = {code: Int, installed: Bool, stderr: Str, stdout: Str, leftovers: List[Str]}

proc run_installer(ctx, os_name: Str, failure: Str) -> InstallOutcome {
  let directory = test.temp_dir(ctx, name: f"installer-{os_name}-{failure}")?
  let bin = directory / "bin"
  let scratch = directory / "scratch"
  let home = directory / "home"
  bin.mkdir()?
  scratch.mkdir()?
  home.mkdir()?
  h.install_stub(bin, "uname", f"case \"$1\" in -s) echo {os_name};; -m) echo arm64;; -sm) echo 'Darwin arm64';; esac\n")
  h.install_stub(bin, "id", "echo 0\n")
  h.install_stub(bin, "install", f"echo installed > '{directory.display()}/installed'; exit 99\n")
  let digest = hash.sha256(bytes.from_text("binary")).hex()
  let suffix = if os_name == "Linux" { "unknown-linux-musl" } else { "apple-darwin" }
  let asset = "stats-1.0.0-aarch64-" + suffix
  let manifest = if failure == "missing" {
    f"{digest} other"
  } else if failure == "malformed" {
    f"bad {asset}"
  } else if failure == "mismatch" {
    "0".repeat(64)? + " " + asset
  } else if failure == "duplicate" {
    f"{digest} {asset}\n{digest} {asset}"
  } else {
    f"{digest} {asset}"
  }
  let manifest_path = directory / "manifest"
  manifest_path.write(manifest)?
  let download_body = if failure == "download" {
    "exit 22"
  } else {
    f"/bin/cat '{manifest_path.display()}' > \"$3\""
  }
  h.install_stub(bin, "curl", f"case \"$4\" in *SHA256SUMS) {download_body};; *) printf binary > \"$3\";; esac\n")
  if failure != "verifier" {
    h.link_tool(bin, "sha256sum")
  } else {
    h.install_stub(bin, "sha256sum", "exit 127\n")
  }
  let env: Record = {
    PATH: h.tool_path(bin),
    TMPDIR: scratch.display(),
    HOME: home.display(),
    STATS_VERSION: "v1.0.0",
    STATS_INSTALL_DIR: (directory / "install").display(),
    STATS_CONFIG_DIR: (directory / "config").display(),
  }
  let result = h.run_script(ctx.xsh_bin, p"install.xsh", [], env, p".", b"")?
  let leftovers: List[Str] = collect {
    for entry in fs.children(scratch)? {
      yield entry.name
    }
  }
  return {
    code: result.code,
    installed: (directory / "installed").exists()?,
    stderr: result.stderr,
    stdout: result.stdout,
    leftovers: leftovers |> sort(),
  }
}

test installer_linux_failure_modes { |ctx|
  for failure in ["download", "missing", "duplicate", "malformed", "verifier", "mismatch", "none"] {
    let outcome = run_installer(ctx, "Linux", failure)
    assert outcome.installed == (failure == "none"), f"Linux {failure}: {outcome.stdout}{outcome.stderr}"
    let expected = if failure == "none" { 99 } else if failure == "download" { 22 } else { 1 }
    assert outcome.code == expected, f"Linux {failure}: {outcome.code} {outcome.stderr}"
    assert outcome.leftovers.is_empty(), f"Linux {failure} left {outcome.leftovers.join(", ")}"
  }
}

test installer_darwin_failure_modes { |ctx|
  for failure in ["download", "missing", "duplicate", "malformed", "verifier", "mismatch", "none"] {
    let outcome = run_installer(ctx, "Darwin", failure)
    assert outcome.installed == (failure == "none"), f"Darwin {failure}: {outcome.stdout}{outcome.stderr}"
    let expected = if failure == "none" { 99 } else if failure == "download" { 22 } else { 1 }
    assert outcome.code == expected, f"Darwin {failure}: {outcome.code} {outcome.stderr}"
    assert outcome.leftovers.is_empty(), f"Darwin {failure} left {outcome.leftovers.join(", ")}"
  }
}
