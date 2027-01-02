##! Shared constants and command builders for the agent build.

const LLVM_RELEASE = "release-b29e4d07a2b9a5e72319b37429cf375149212755"
const LLVM_VERSION = "23.1.5"
const LLVM_SHA256_X86_64 = "de3f6d0ad089391482147c61648c511c500b25289132fe7f2c446a0905406d2a"
const LLVM_SHA256_AARCH64 = "4d8b637d65ed0299c8b7852c1e7e1d41f7141346ce31e707f0975ff67460121e"
const ALPINE_IMAGE = "oci.17166969.xyz/fleet/alpine@sha256:2d75a80170d9754876d0afe00242df944d95f78d69098c39b1651fcb5aa789c4"
const RUSTUP_VERSION = "1.29.3"
const RUSTUP_SHA256_X86_64 = "1552169aba2836777136ccff7a381e95c17233b5d8250cd5e10ae3cb971bfcfc"
const RUSTUP_SHA256_AARCH64 = "956deacdc27ab82ae7ac821d5d3e9e95e4795d476d17efe99743bb8531ca1031"

## The actual LLVM release name used by the build.
export pure llvm_release() -> Str { LLVM_RELEASE }
## The pinned LLVM version.
export pure llvm_version() -> Str { LLVM_VERSION }
## The pinned Alpine build image.
export pure alpine_image() -> Str { ALPINE_IMAGE }
## The pinned rustup version.
export pure rustup_version() -> Str { RUSTUP_VERSION }

## The LLVM archive SHA-256 for one agent architecture.
export pure llvm_sha(arch: Str) -> Str {
  if arch == "aarch64" { LLVM_SHA256_AARCH64 } else { LLVM_SHA256_X86_64 }
}

## The rustup init SHA-256 for one agent architecture.
export pure rustup_sha(arch: Str) -> Str {
  if arch == "aarch64" { RUSTUP_SHA256_AARCH64 } else { RUSTUP_SHA256_X86_64 }
}

## The toolchain archive name for one architecture.
export pure llvm_package(arch: Str) -> Str {
  f"clang+llvm-{LLVM_VERSION}-{arch}-linux-musl"
}

## The download URL for one architecture's toolchain archive.
export pure llvm_url(arch: Str) -> Str {
  f"https://github.com/laputa-systems/llvm-prebuilt-musl/releases/download/{LLVM_RELEASE}/{llvm_package(arch)}.tar.xz"
}

## The rust target triple for one architecture.
export pure rust_target(arch: Str) -> Str { f"{arch}-unknown-linux-musl" }

## The Cargo env suffix for one rust target.
export pure cargo_suffix(target: Str) -> Str { target.replace("-", with: "_") }

## The Cargo env uppercase target for one rust target.
export pure cargo_upper(target: Str) -> Str { target.replace("-", with: "_").upper() }

## The architecture component of one rust target.
export pure target_arch(target: Str) -> Str {
  if let index = target.find("-") { target[..index] } else { target }
}

## The clang arguments that compile the BPF block-latency probe.
export pure probe_arguments(clang: Str, source: Str, output: Str) -> List[Str] {
  [clang, "--target=bpf", "-ffreestanding", "-nostdinc", "-O2", "-g", "-c", source, "-o", output]
}

## The clang arguments that build libgcc_s from the toolchain's libunwind.
export pure libgcc_arguments(clang: Str, arch: Str, toolchain: Str, output: Str) -> List[Str] {
  [clang, f"--target={arch}-linux-musl", "-shared", "-nostdlib", "-fuse-ld=lld", "-Wl,-soname,libgcc_s.so.1", "-Wl,--whole-archive", f"{toolchain}/lib/libunwind.a", "-Wl,--no-whole-archive", "-L/usr/lib", "-o", output]
}

## The C compiler flag values for one architecture and sysroot.
export pure cflags(arch: Str) -> Str {
  f"--target={arch}-linux-musl --sysroot=/"
}

## The Cargo linker rustflags for one architecture and sysroot.
export pure linker_rustflags(arch: Str) -> Str {
  f"-Clink-self-contained=no -Clink-arg=--target={arch}-linux-musl -Clink-arg=--sysroot=/"
}
