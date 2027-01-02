##! Parity checks for the statsctl build helper.
##! Expected output was recorded once from scripts/build-statsctl.sh at c7a90118 into tools/fixtures/statsctl_build_expected.json.
use project
use statsctl_build

test recorded_build_scenarios_match_reference {
  let expected = json.read(p"tools/fixtures/statsctl_build_expected.json")?.require(Map[Any])?
  let scenarios = expected.get("scenarios")?.require(Map[Any])?
  for name in ["built", "missing-vite", "default-version", "missing-cargo"] {
    let base = p".work/tmp/statsctl-build-test"
    base.remove()?
    let root = base / name
    (root / "agent").mkdir()?
    (root / "scripts").mkdir()?
    (root / "cloudflare/node_modules/.bin").mkdir()?
    (root / "dist").mkdir()?
    match name {
      "missing-cargo" => {}
      "default-version" => { (root / "agent/Cargo.toml").write("[package]\nname = \"stats\"\n")? }
      else => { (root / "agent/Cargo.toml").write("[package]\nname = \"stats\"\nversion = \"0.1.0\"\n")? }
    }
    if name != "missing-vite" {
      (root / "cloudflare/node_modules/.bin/vite").symlink(to: Path("/usr/bin/true"))?
    }
    (root / "dist/statsctl-0.1.0.mjs").write("console.log(\"statsctl\");\n")?
    (root / "scripts/build-statsctl.xsh").write(p"scripts/build-statsctl.xsh".read_text()?)?

    let scenario = scenarios.get(name)?.require(Map[Any])?
    let plan = process.command_argv("xsh", ["xsh", (root / "scripts/build-statsctl.xsh").display()])
    let result = process.capture(plan)?
    let root_text = root.resolve()?.display()
    let stdout = result.stdout.decode_lossy().replace(root_text, with: "<ROOT>")
    let stderr = result.stderr.decode_lossy().replace(root_text, with: "<ROOT>")
    let code = result.status.exit_code()?
    assert code == scenario.get("exitCode")?.require(Int)?, f"{name}: exit {code}"
    assert stdout == scenario.get("stdout")?.require(Str)?, f"{name}: stdout {stdout}"
    assert stderr == scenario.get("stderr")?.require(Str)?, f"{name}: stderr {stderr}"

    let files = scenario.get("files")?.require(Map[Any])?
    let dist = root / "dist"
    var actual_names: List[Str] = []
    for item in fs.children(dist)? { actual_names += [item.name] }
    actual_names = actual_names |> sort()
    var expected_names: List[Str] = []
    for {key, value} in files { expected_names += [key] }
    assert actual_names == expected_names, f"{name}: files {actual_names.join(",")}"
    for {key, value} in files {
      let entry = value.require(Map[Any])?
      let path = dist / key
      if entry.get("type")?.require(Str)? == "symlink" {
        assert path.is_symlink()?, f"{name}: {key} is not a symlink"
        assert path.readlink()?.display() == entry.get("target")?.require(Str)?, f"{name}: {key} target"
      } else {
        assert path.is_file()?, f"{name}: {key} is not a file"
        let metadata = path.metadata()?
        assert metadata.executable == entry.get("executable")?.require(Bool)?, f"{name}: {key} executable"
        assert metadata.mode % 512 == entry.get("mode")?.require(Int)?, f"{name}: {key} mode"
        assert path.read_text()? == entry.get("content")?.require(Str)?, f"{name}: {key} content"
      }
    }
  }
  p".work/tmp/statsctl-build-test".remove()?
}

test version_extraction_matches_first_version_line {
  assert (project.cargo_version("[package]\nversion = \"1.2.3\"\nversion = \"9.9.9\"\n") ?? "") == "1.2.3"
  assert project.cargo_version("[package]\nname = \"x\"\n") == null
  assert (project.cargo_version("rust-version = \"1.89\"\nversion = \"0.2.0\"\n") ?? "") == "0.2.0"
}
