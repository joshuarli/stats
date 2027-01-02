##! Invocation-relative path resolution shared by credential, policy, evidence and backup files.

## Resolve a relative file argument the way pnpm's INIT_CWD defines it, else the current directory.
export proc resolve(file: Str) -> Result[Path, Error] {
  let base = if let Ok(value) = env.get("INIT_CWD") { value } else { fs.cwd()?.display() }
  let target = Path(file)
  if file.starts_with("/") { return Ok(target.normalize()) }
  Ok((Path(base) / target).normalize())
}

## Resolve a path argument that is already a Path.
export proc resolve_path(path: Path) -> Result[Path, Error] {
  let text = path.display()
  resolve(text)
}
