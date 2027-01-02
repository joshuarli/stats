##! Parity checks for the agent build helpers.
##! Expected build-probe output was recorded once from agent/scripts/build-probe.sh at c7a90118 into tools/fixtures/agent_build_expected.json.
use agent_build

test build_probe_matches_recorded_reference {
  let expected = json.read(p"tools/fixtures/agent_build_expected.json")?.require(Map[Any])?
  let scenarios = expected.get("scenarios")?.require(Map[Any])?
  for name in ["missing-clang", "true-clang"] {
    let base = p".work/tmp/agent-build-test"
    base.remove()?
    let root = base / name
    (root / "agent/scripts").mkdir()?
    (root / "agent/bpf").mkdir()?
    (root / "agent/bpf/block_latency.bpf.c").write("int x;\n")?
    (root / "agent/scripts/build-probe.xsh").write(p"agent/scripts/build-probe.xsh".read_text()?)?
    let scenario = scenarios.get(name)?.require(Map[Any])?
    let argv = [item.require(Str)? for item in scenario.get("args")?.require(List[Any])?]
    let plan = process.command_argv("xsh", ["xsh", (root / "agent/scripts/build-probe.xsh").display(), "--", @argv], env: {LLVM_CLANG: ""})
    let result = process.capture(plan)?
    let root_text = root.resolve()?.display()
    let stdout = result.stdout.decode_lossy().replace(root_text, with: "<ROOT>")
    let stderr = result.stderr.decode_lossy().replace(root_text, with: "<ROOT>")
    assert result.status.exit_code()? == scenario.get("exitCode")?.require(Int)?, f"{name}: exit"
    assert stdout == scenario.get("stdout")?.require(Str)?, f"{name}: stdout {stdout}"
    assert stderr == scenario.get("stderr")?.require(Str)?, f"{name}: stderr {stderr}"
  }
  p".work/tmp/agent-build-test".remove()?
}

test target_helpers_match_the_shell_translations {
  assert agent_build.target_arch("aarch64-unknown-linux-musl") == "aarch64"
  assert agent_build.cargo_suffix("aarch64-unknown-linux-musl") == "aarch64_unknown_linux_musl"
  assert agent_build.cargo_upper("aarch64-unknown-linux-musl") == "AARCH64_UNKNOWN_LINUX_MUSL"
  assert agent_build.rust_target("x86_64") == "x86_64-unknown-linux-musl"
  assert agent_build.probe_arguments("/toolchain/bin/clang", "/repo/a.c", "/repo/a.o") == ["/toolchain/bin/clang", "--target=bpf", "-ffreestanding", "-nostdinc", "-O2", "-g", "-c", "/repo/a.c", "-o", "/repo/a.o"]
  assert agent_build.cflags("aarch64") == "--target=aarch64-linux-musl --sysroot=/"
  assert agent_build.linker_rustflags("aarch64") == "-Clink-self-contained=no -Clink-arg=--target=aarch64-linux-musl -Clink-arg=--sysroot=/"
}
