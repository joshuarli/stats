##! Build static Linux agent binaries in the pinned Alpine image and check their ELF tables.
use agent_build
use execute
use project

# rustc still passes -static -no-pie for the aarch64 musl target, and clang rejects
# -static-pie alongside -no-pie; the build materializes the equivalent scratch wrapper.
const STATIC_PIE_WRAPPER = r"""#!/bin/sh
set -eu

static=
cross=
for argument in "$@"; do
  case "$argument" in
    -static) static=1 ;;
    --target=*) cross=1 ;;
  esac
done
test -n "$static" && test -n "$cross" || exec "$TOOLCHAIN/bin/clang" "$@"
for argument in "$@"; do
  shift
  test "$argument" = -no-pie || set -- "$@" "$argument"
done
exec "$TOOLCHAIN/bin/clang" "$@" -static-pie
"""

let script = process.script_path()?
let repo = script.resolve()?.parent().parent().parent()
let agent = repo / "agent"
let dist = agent / "dist"

var archs: List[Str] = []
if args.is_empty() {
  archs = ["x86_64", "aarch64"]
} else {
  for arch in args {
    if arch != "x86_64" and arch != "aarch64" {
      eprint "usage: build-static.xsh [x86_64|aarch64]..."
      exit 2
    }
    archs += [arch]
  }
}

if process.which("docker") is Err(_) {
  eprint "docker is required for static musl builds"
  exit 1
}

let cargo_toml = agent / "Cargo.toml"
let version = if cargo_toml.exists()? { project.cargo_version(cargo_toml.read_text()?) ?? "" } else { "" }
if version == "" { exit 1 }
let toolchain_toml = repo / "rust-toolchain.toml"
let channel = if toolchain_toml.exists()? { project.rust_channel(toolchain_toml.read_text()?) ?? "" } else { "" }
if channel == "" { exit 1 }

dist.mkdir(parents: true)?
let cache = repo / ".work/llvm-agent-build"
cache.mkdir(parents: true)?
let sums = dist / "SHA256SUMS"
sums.write("")?

for arch in archs {
  let target = agent_build.rust_target(arch)
  let package = agent_build.llvm_package(arch)
  let archive = cache / f"{package}.tar.xz"
  let llvm_sha = agent_build.llvm_sha(arch)
  let rustup_sha = agent_build.rustup_sha(arch)

  if !archive.exists()? {
    let part = cache / f"{package}.tar.xz.part"
    let download = process.command_argv("curl", ["curl", "--proto", "=https", "--tlsv1.2", "-fsSL", "-o", part.display(), agent_build.llvm_url(arch)])
    let code = execute.status(download)?
    if code != 0 { exit code }
    part.rename(to: archive)?
  }
  let actual_sha = hash.sha256(archive)?.hex()
  if actual_sha != llvm_sha {
    eprint f"{archive.display()} does not match its pinned sha256"
    exit 1
  }

  let toolchain_dir = cache / llvm_sha / package
  let clang = toolchain_dir / "bin/clang"
  let clang_ready = match fs.access(clang, execute: true) {
    Ok(allowed) => allowed
    Err(_) => false
  }
  if !clang_ready {
    let hash_dir = cache / llvm_sha
    hash_dir.remove()?
    let extraction = cache / f"{llvm_sha}.part"
    extraction.mkdir(parents: true)?
    let untar = process.command_argv("tar", ["tar", "-xf", archive.display(), "-C", extraction.display()])
    let code = execute.status(untar)?
    if code != 0 { exit code }
    extraction.rename(to: hash_dir)?
  }

  let image = f"stats-agent-build:{arch}"
  let build_log = cache / f"docker-build-{arch}.log"
  build_log.write("")?
  let build_args = [
    "docker", "build", "--platform", f"linux/{arch}",
    "--build-arg", f"ALPINE_IMAGE={agent_build.alpine_image()}",
    "--build-arg", f"RUSTUP_VERSION={agent_build.rustup_version()}",
    "--build-arg", f"RUSTUP_SHA256={rustup_sha}",
    "--build-arg", f"RUST_CHANNEL={channel}",
    "--build-arg", f"RUST_TARGET={target}",
    "-t", image, (agent / "build").display(),
  ]
  let build_plan = process.command_argv("docker", build_args, stdout: build_log, stderr: build_log, stdout_append: true, stderr_append: true)
  let build_code = execute.status(build_plan)?
  if build_code != 0 {
    io.write_stderr_bytes(build_log.read_bytes()?)?
    io.flush_stderr()?
    exit 1
  }

  let cargo_dir = cache / f"cargo-{arch}"
  let target_dir = cache / f"target-{arch}"
  cargo_dir.mkdir(parents: true)?
  target_dir.mkdir(parents: true)?
  let unwind = cargo_dir / "unwind"
  unwind.mkdir(parents: true)?
  let ids = unix.id()?
  let user = f"{ids.uid}:{ids.gid}"
  let base = [
    "docker", "run", "--rm", "--platform", f"linux/{arch}", "--user", user,
    "-v", f"{repo.display()}:/repo",
    "-v", f"{toolchain_dir.display()}:/toolchain:ro",
    "-v", f"{cargo_dir.display()}:/cache/cargo",
    "-v", f"{target_dir.display()}:/cache/target",
    "-e", "TOOLCHAIN=/toolchain",
    "-e", "CARGO_HOME=/cache/cargo",
    "-e", "CARGO_TARGET_DIR=/cache/target",
    "-e", "HOME=/tmp",
  ]

  let libgcc_command = agent_build.libgcc_arguments("/toolchain/bin/clang", arch, "/toolchain", "/cache/cargo/unwind/libgcc_s.so.1")
  var libgcc_args = base
  libgcc_args += [image, @libgcc_command]
  let libgcc_plan = process.command_argv("docker", libgcc_args)
  let libgcc_code = execute.status(libgcc_plan)?
  if libgcc_code != 0 { exit libgcc_code }

  let unwind_link = unwind / "libgcc_s.so"
  unwind_link.remove()?
  unwind_link.symlink(to: Path("libgcc_s.so.1"))?

  let probe_out = repo / ".work/bpf"
  probe_out.mkdir(parents: true)?
  let probe_command = agent_build.probe_arguments("/toolchain/bin/clang", "/repo/agent/bpf/block_latency.bpf.c", "/repo/.work/bpf/block_latency.bpf.o")
  var probe_args = base
  probe_args += [image, @probe_command]
  let probe_plan = process.command_argv("docker", probe_args, stdout: Path("/dev/null"))
  let probe_code = execute.status(probe_plan)?
  if probe_code != 0 { exit probe_code }

  let suffix = agent_build.cargo_suffix(target)
  let upper = agent_build.cargo_upper(target)
  let linker = if arch == "aarch64" {
    let wrapper = cache / "static-pie-clang"
    wrapper.write(STATIC_PIE_WRAPPER, mode: 0o755)?
    "/repo/.work/llvm-agent-build/static-pie-clang"
  } else {
    "/toolchain/bin/clang"
  }
  let cargo_env = [
    "-e", "LD_LIBRARY_PATH=/cache/cargo/unwind",
    "-e", "LIBRARY_PATH=/cache/cargo/unwind",
    "-e", f"CC_{suffix}=/toolchain/bin/clang",
    "-e", f"AR_{suffix}=/toolchain/bin/llvm-ar",
    "-e", f"CFLAGS_{suffix}={agent_build.cflags(arch)}",
    "-e", f"CARGO_TARGET_{upper}_LINKER={linker}",
    "-e", f"CARGO_TARGET_{upper}_RUSTFLAGS={agent_build.linker_rustflags(arch)}",
  ]
  var cargo_args = base
  cargo_args += cargo_env
  cargo_args += ["--workdir", "/repo/agent", image, "cargo", "build", "--release", "--locked", "--target", target, "--features", "block-latency"]
  let cargo_plan = process.command_argv("docker", cargo_args)
  let cargo_code = execute.status(cargo_plan)?
  if cargo_code != 0 { exit cargo_code }

  let built = target_dir / target / "release/stats"
  let destination = dist / f"stats-{version}-{target}"
  built.copy(to: destination, overwrite: true)?

  let elf_txt = Path(f"{destination.display()}.elf.txt")
  var readobj_args = base
  readobj_args += [image, "/toolchain/bin/llvm-readobj", "--elf-output-style=GNU", "--program-headers", "--dynamic-table", f"/repo/agent/dist/{destination.name()}"]
  let readobj_plan = process.command_argv("docker", readobj_args, stdout: elf_txt)
  let readobj_code = execute.status(readobj_plan)?
  if readobj_code != 0 { exit readobj_code }
  let elf_text = elf_txt.read_text()?
  if "INTERP" in elf_text or "NEEDED" in elf_text {
    eprint f"{target} has a dynamic interpreter or dependency"
    exit 1
  }

  let line = f"{hash.sha256(destination)?.hex()}  {destination.name()}\n"
  let previous = if sums.exists()? { sums.read_text()? } else { "" }
  sums.write(previous + line)?
}

io.write_stdout(sums.read_text()?)?
