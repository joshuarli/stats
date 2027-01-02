##! Build a release agent for the host platform and record its checksum.
use project

let script = process.script_path()?
let repo = script.resolve()?.parent().parent().parent()
let agent = repo / "agent"
let dist = agent / "dist"
let cargo_toml = agent / "Cargo.toml"
let version = if cargo_toml.exists()? { project.cargo_version(cargo_toml.read_text()?) ?? "" } else { "" }
if version == "" { exit 1 }
dist.mkdir(parents: true)?

let host = system.uname()?
match host.sysname {
  "Linux" => {
    let xsh = process.which("xsh")?
    let static_script = repo / "agent/scripts/build-static.xsh"
    let plan = process.command_argv(xsh, [xsh.display(), static_script.display()])
    match process.run(plan) {
      Ok(status) => {
        if !status.ok { exit status.shell_code()? }
      }
      Err(error) => {
        eprint $error.message
        exit 1
      }
    }
  },
  "Darwin" => {
    if host.machine == "arm64" {
      let plan = process.command_argv("cargo", ["cargo", "build", "--release", "--locked"], cwd: agent)
      match process.run(plan) {
        Ok(status) => {
          if !status.ok { exit status.shell_code()? }
        }
        Err(error) => {
          eprint $error.message
          exit 1
        }
      }
      let name = f"stats-{version}-aarch64-apple-darwin"
      let source = agent / "target/release/stats"
      let destination = dist / name
      match source.copy(to: destination, overwrite: true) {
        Ok(_) => {}
        Err(error) => {
          eprint $error.message
          exit 1
        }
      }
      let line = f"{hash.sha256(destination)?.hex()}  {name}\n"
      let sums = dist / "SHA256SUMS"
      let previous = if sums.exists()? { sums.read_text()? } else { "" }
      sums.write(previous + line)?
    } else {
      eprint "macOS build supported on arm64 only"
      exit 1
    }
  },
  other => {
    eprint f"unsupported OS: {other}"
    exit 1
  },
}
