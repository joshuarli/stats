##! Install the xsht pinned in .github/xsh-checker.lock beside the xsh running this script, and put both on PATH.
##! Usage: sh .github/xsh .github/actions/setup-xsh/install.xsh

cli main() {
  let host = system.uname()?
  let target = match f"{host.sysname} {host.machine}" {
    "Darwin arm64" => "aarch64-apple-darwin",
    "Linux x86_64" => "x86_64-unknown-linux-musl",
    "Linux aarch64" | "Linux arm64" => "aarch64-unknown-linux-musl",
    other => { fail f"no pinned xsht for {other}" },
  }
  var pin: List[Str] = []
  for line in p".github/xsh-checker.lock".read_lines()? {
    let fields = line.fields()
    if fields.len() == 5 and fields[0] == target { pin = fields }
  }
  if pin.is_empty() { fail f"no xsht is pinned for {target}" }
  let url = pin[1]
  if !url.starts_with("https://") { fail "the pinned xsht URL must use HTTPS" }

  let directory = fp"{env.get("RUNNER_TEMP")?}/xsh-pinned/bin"
  let checker = directory / "xsht"
  let staged = directory / "xsht.part"
  run curl -fsSL --proto "=https" --proto-redir "=https" --retry 3 --connect-timeout 10 -o $staged $url
  let size = staged.metadata()?.size
  let digest = hash.sha256(staged)?.hex()
  if f"{size}" != pin[2] or digest != pin[3] {
    staged.remove()?
    fail f"{url} does not match its pinned size and SHA-256"
  }
  run chmod 700 $staged
  staged.rename(to: checker, overwrite: true)?
  run $checker --startup

  let github_path = fp"{env.get("GITHUB_PATH")?}"
  github_path.write(github_path.read_text()? + f"{directory}\n")?
}
