##! Write SHA256SUMS for the assets in a directory, keeping the lines that the release already publishes for other assets.
##! Usage: release-sums.xsh DIRECTORY TAG
use release

cli main(directory: Path, tag: Str) {
  let repository = env.get("GITHUB_REPOSITORY")?
  let origin = env.get("GITHUB_SERVER_URL") ?? "https://github.com"
  let url = f"{origin}/{repository}/releases/download/{tag}/SHA256SUMS"
  let reply = net.request({method: "GET", url: url, timeout: 30s, redirects: 5, max_body_bytes: 1048576})?
  let published = match reply.status {
    200 => reply.body.utf8()?,
    404 => "",
    other => { fail f"{url} answered HTTP {other}" },
  }
  var current: Map[Str] = {}
  for entry in fs.children(directory)? {
    if entry.name != "SHA256SUMS" { current[entry.name] = hash.sha256(entry.path)?.hex() }
  }
  if current.is_empty() { fail f"no release assets in {directory}" }
  let sums = release.merge(published, current)
  (directory / "SHA256SUMS").write(sums)?
  io.write_stdout(sums)?
}
