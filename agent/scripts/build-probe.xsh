##! Build the BPF block-latency probe object with a clang that has the BPF backend.
use agent_build

let script = process.script_path()?
let repo = script.resolve()?.parent().parent().parent()
var clang: Str? = null
if !args.is_empty() and args[0] != "" {
  clang = args[0]
} else {
  let from_env = env.get("LLVM_CLANG") ?? null
  if from_env != null and from_env != "" { clang = from_env }
}
if clang == null {
  let matches = (repo / ".work/llvm-agent-build").glob("*/clang+llvm-*-linux-musl/bin/clang") ?? []
  if !matches.is_empty() {
    clang = matches[matches.len() - 1].display()
  }
}
var usable = false
if let candidate = clang {
  match fs.access(Path(candidate), execute: true) {
    Ok(allowed) => { usable = allowed }
    Err(_) => {}
  }
}
if !usable {
  eprint "no clang with the BPF backend found"
  eprint "pass a clang with the BPF backend as the first argument, or set LLVM_CLANG"
  eprint "(the pinned llvm-prebuilt-musl release needs the BPF backend)"
  exit 2
}

let out = repo / ".work/bpf/block_latency.bpf.o"
out.parent().mkdir(parents: true)?
let selected = clang ?? ""
let argv = agent_build.probe_arguments(selected, (repo / "agent/bpf/block_latency.bpf.c").display(), out.display())
let plan = process.command_argv(selected, argv)
match process.run(plan) {
  Ok(status) => {
    if !status.ok { exit status.shell_code()? }
  }
  Err(error) => {
    eprint $error.message
    exit 1
  }
}
print out.display()
