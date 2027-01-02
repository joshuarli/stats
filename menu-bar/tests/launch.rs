use std::process::Command;

/// The link stubs promise symbols; only a launch proves that the running system has them all.
#[test]
fn the_program_launches_and_draws_a_view() {
    let output = std::path::Path::new(env!("CARGO_TARGET_TMPDIR")).join("ram.png");
    let _ = std::fs::remove_file(&output);
    let run = Command::new(env!("CARGO_BIN_EXE_stats-menu-bar"))
        .args(["--fixture", "fixtures/fixture.json", "--view", "ram", "--capture"])
        .arg(&output)
        .output()
        .unwrap();
    assert!(run.status.success(), "{}", String::from_utf8_lossy(&run.stderr));
    assert!(std::fs::read(&output).unwrap().starts_with(b"\x89PNG"));
}
