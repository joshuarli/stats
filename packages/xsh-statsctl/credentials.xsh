##! Owner-only credential files with the reference mode, shape and symlink guards.
use paths
use remote

const MAX_CREDENTIAL_FILE_BYTES = 4096

## Validated credential file path and parsed JSON object.
export type Credential = {path: Str, fields: Map[Any]}

proc destination(file: Str, replace: Bool) -> Result[Path, Error] {
  let path = paths.resolve(file)?
  let shown = path.display()
  match fs.stat(path, follow_symlinks: false) {
    Ok(info) => {
      if info.kind == "symlink" { return Err(remote.auth("credential_file_invalid", f"{shown} is a symbolic link; refusing to write through it")) }
      if info.kind != "file" { return Err(remote.auth("credential_file_invalid", f"{shown} is not a regular file")) }
      if info.mode.word_and(0o077) != 0 { return Err(remote.auth("credential_file_mode", f"{shown} must not be readable by group or others; run: chmod 600 {shown}")) }
      if !replace { return Err(remote.auth("credential_file_exists", f"{shown} already exists; choose another path or remove it")) }
      Ok(path)
    }
    Err(problem) => {
      return Ok(path) when problem is NotFound
      Err(remote.auth("credential_file_unreadable", f"cannot inspect the credential file {shown}"))
    }
  }
}

## Check that a credential destination can be written, refusing symlinks, loose modes and existing files.
export proc prepare_write(file: Str, replace: Bool) -> Result[Path, Error] {
  destination(file, replace)
}

## Report whether a credential path exists, refusing only unreadable directories.
export proc exists(file: Str) -> Result[Bool, Error] {
  let path = paths.resolve(file)?
  match fs.stat(path, follow_symlinks: false) {
    Ok(_) => Ok(true)
    Err(problem) => {
      return Ok(false) when problem is NotFound
      Err(remote.auth("credential_file_unreadable", f"cannot inspect the credential file {path.display()}"))
    }
  }
}

## Read a mode-0600 credential JSON object without following symlinks.
export proc read_json(file: Str, shape: Str) -> Result[Credential, Error] {
  let path = paths.resolve(file)?
  let shown = path.display()
  let found = fs.stat(path, follow_symlinks: false)
  if found is Err(_) { return Err(remote.auth("credential_file_unreadable", f"cannot open the credential file {shown}")) }
  let info = found?
  if info.kind == "symlink" { return Err(remote.auth("credential_file_unreadable", f"cannot open the credential file {shown}")) }
  if info.kind != "file" { return Err(remote.auth("credential_file_unreadable", f"{shown} is not a regular file")) }
  if info.mode.word_and(0o077) != 0 {
    return Err(remote.auth("credential_file_mode", f"{shown} must not be readable by group or others; run: chmod 600 {shown}"))
  }
  if info.size > MAX_CREDENTIAL_FILE_BYTES {
    return Err(remote.auth("credential_file_invalid", f"{shown} is larger than {MAX_CREDENTIAL_FILE_BYTES} bytes"))
  }
  let raw = match path.read_bytes() {
    Ok(value) => value
    Err(_) => { return Err(remote.auth("credential_file_unreadable", f"cannot open the credential file {shown}")) }
  }
  let text = match raw.utf8() {
    Ok(value) => value
    Err(_) => { return Err(remote.auth("credential_file_invalid", f"{shown} is not valid JSON")) }
  }
  let parsed = json.decode(text)
  if parsed is Err(_) { return Err(remote.auth("credential_file_invalid", f"{shown} is not valid JSON")) }
  let value = parsed
  guard let fields = value?.require(Map[Any]) else {
    return Err(remote.auth("credential_file_invalid", f"{shown} must be a JSON object with {shape}"))
  }
  Ok(Credential(path: shown, fields: fields))
}

## Write a credential JSON object atomically with mode 0600.
export proc write_json(file: Str, fields: Map[Any], replace: Bool) -> Result[Str, Error] {
  let path = destination(file, replace)?
  let shown = path.display()
  let pid = process.current_pid()?
  let token = random.secure_bytes(6)?.hex()
  let temporary = fp"{path.parent()}/.{path.name()}.{pid}.{token}.tmp"
  let text = (json.encode(fields) ?? "") + "\n"
  let outcome = try {
    temporary.write(text, mode: 0o600)?
    temporary.rename(to: path, overwrite: replace)?
  }
  match outcome {
    Ok(_) => Ok(shown)
    Err(problem) => {
      let _ = temporary.remove()
      Err(remote.auth("credential_file_unwritable", f"cannot write the credential file {shown}: {problem.message}"))
    }
  }
}
