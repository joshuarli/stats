##! Copy a built macOS binary to its crate's dist directory under its release asset name.
##! Usage: package-macos.xsh CRATE_DIRECTORY BINARY
use project

cli main(crate: Path, binary: Str) {
  guard let version = project.cargo_version((crate / "Cargo.toml").read_text()?) else { fail f"{crate}/Cargo.toml has no version" }
  let dist = crate / "dist"
  dist.mkdir(parents: true)?
  (crate / "target/release" / binary).copy(to: dist / f"{binary}-{version}-aarch64-apple-darwin", overwrite: true)?
}
