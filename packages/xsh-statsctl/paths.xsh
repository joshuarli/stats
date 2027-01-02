##! Path resolution shared by credential, policy, evidence and backup files.

## Resolve a file argument against the current directory.
export proc resolve(file: Str) -> Result[Path, Error] {
  let target = Path(file)
  if file.starts_with("/") { return Ok(target.normalize()) }
  Ok((fs.cwd()? / target).normalize())
}
