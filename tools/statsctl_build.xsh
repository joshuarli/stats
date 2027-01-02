##! Build the Node statsctl bundle and record its checksum.
use project

proc executable(path: Path) -> Bool {
  match fs.access(path, execute: true) {
    Ok(allowed) => allowed
    Err(_) => false
  }
}

proc sha256_file(path: Path) -> Result[Str, Error] {
  let digest = hash.sha256(path)?
  Ok(digest.hex())
}

## Build statsctl in the checkout rooted at repo and return the process status.
export proc build(repo: Path) -> Result[Int, Error] {
  let cloudflare = repo / "cloudflare"
  let dist = repo / "dist"
  dist.mkdir(parents: true)?

  let local = cloudflare / "node_modules/.bin/vite"
  let parent = repo / "node_modules/.bin/vite"
  let vite: Path? = if executable(local) { local } else if executable(parent) { parent } else { null }
  if vite == null {
    eprint "vite not found; run pnpm install"
    return Ok(1)
  }
  let vite_path = vite ?? local
  let build = process.command_argv(vite_path, [vite_path.display(), "build", "--config", "vite.statsctl.config.ts"], cwd: cloudflare)
  let built = process.run(build)
  match built {
    Ok(status) => {
      if !status.ok { return Ok(status.shell_code()?) }
    }
    Err(_) => { return Ok(1) }
  }

  let cargo_toml = repo / "agent/Cargo.toml"
  var version = "0.1.0"
  if cargo_toml.exists()? {
    version = project.cargo_version(cargo_toml.read_text()?) ?? "0.1.0"
  } else {
    eprint f"grep: {cargo_toml.display()}: No such file or directory"
  }
  let out = dist / f"statsctl-{version}.mjs"
  let metadata = out.metadata()?
  let umask = fs.umask()?
  let permissions = metadata.mode % 4096
  let granted = permissions % 512
  var mode = permissions
  for bit in [64, 8, 1] {
    if (granted / bit) % 2 == 0 and (umask / bit) % 2 == 0 {
      mode += bit
    }
  }
  out.chmod(mode)?

  let link = dist / "statsctl.mjs"
  link.remove()?
  link.symlink(to: Path(out.name()))?

  let line = f"{sha256_file(out)?}  {out.name()}\n"
  let sums = dist / "SHA256SUMS.statsctl"
  let previous = if sums.exists()? { sums.read_text()? } else { "" }
  sums.write(previous + line)?

  print f"Built {out.display()}"
  Ok(0)
}
