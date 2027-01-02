##! Build the macOS menu-bar app and copy it to menu-bar/dist under its release asset name.
use project

cli main() {
  let app = p"menu-bar"
  guard let version = project.cargo_version((app / "Cargo.toml").read_text()?) else { fail "menu-bar/Cargo.toml has no version" }
  cd (app) { run cargo build --release --locked --bin stats-menu-bar }?
  let dist = app / "dist"
  dist.mkdir(parents: true)?
  (app / "target/release/stats-menu-bar").copy(to: dist / f"stats-menu-bar-{version}-aarch64-apple-darwin", overwrite: true)?
}
