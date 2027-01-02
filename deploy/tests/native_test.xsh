use helper as h

const LOG_FUNCTION = r"""log() { name=$1; shift; { printf '%s' "$name"; for arg; do printf ' [%s]' "$arg"; done; printf '\n'; } >> "$STUB_LOG"; }
"""

proc read_lines_or_empty(path: Path) -> List[Str] {
  match path.read_lines() {
    Ok(lines) => lines
    Err(_) => []
  }
}

proc tree_entries(dir: Path) -> List[Str] {
  let names: List[Str] = collect {
    for entry in fs.children(dir)? {
      yield entry.name
    }
  }
  return names |> sort()
}

test cleanup_guard_allows_an_unreferenced_directory { |ctx|
  let directory = test.temp_dir(ctx, name: "cleanup-guard-ok")?
  let target = directory / "recovery"
  let bin = directory / "bin"
  let proc_dir = directory / "proc"
  target.mkdir()?
  bin.mkdir()?
  (proc_dir / "4242").mkdir()?
  h.install_stub(bin, "pgrep", "echo 4242\n")
  let config = directory / "conf"
  config.write("recovery_dir=/elsewhere\n")?
  let env: Record = { PATH: h.tool_path(bin), GUARD_PROC_ROOT: proc_dir.display() }
  let result = h.run_script(ctx.xsh_bin, p"deploy/native/cleanup-guard.xsh", [target.display(), config.display()], env, p".", b"")?
  assert result.code == 0, result.stderr
  assert rx"not referenced".matches(result.stdout)
}

test cleanup_guard_refuses_a_configured_live_recovery_directory { |ctx|
  let directory = test.temp_dir(ctx, name: "cleanup-guard-config")?
  let target = directory / "recovery"
  let bin = directory / "bin"
  let proc_dir = directory / "proc"
  target.mkdir()?
  bin.mkdir()?
  (proc_dir / "4242").mkdir()?
  h.install_stub(bin, "pgrep", "echo 4242\n")
  let config = directory / "conf"
  config.write(f"recovery_dir=\"{target.display()}\"\n")?
  let env: Record = { PATH: h.tool_path(bin), GUARD_PROC_ROOT: proc_dir.display() }
  let result = h.run_script(ctx.xsh_bin, p"deploy/native/cleanup-guard.xsh", [target.display(), config.display()], env, p".", b"")?
  assert result.code == 1
  assert rx"refusing to remove".matches(result.stderr)
  assert rx"recovery_dir".matches(result.stderr)
}

test cleanup_guard_refuses_a_qemu_process_whose_cwd_is_the_directory { |ctx|
  let directory = test.temp_dir(ctx, name: "cleanup-guard-cwd")?
  let target = directory / "recovery"
  let bin = directory / "bin"
  let proc_dir = directory / "proc"
  target.mkdir()?
  bin.mkdir()?
  (proc_dir / "4242").mkdir()?
  h.install_stub(bin, "pgrep", "echo 4242\n")
  (proc_dir / "4242/cwd").symlink(to: target)?
  (proc_dir / "4242/cmdline").write("qemu-system-x86_64\0-daemonize\0")?
  let config = directory / "conf"
  config.write("recovery_dir=/elsewhere\n")?
  let env: Record = { PATH: h.tool_path(bin), GUARD_PROC_ROOT: proc_dir.display() }
  let result = h.run_script(ctx.xsh_bin, p"deploy/native/cleanup-guard.xsh", [target.display(), config.display()], env, p".", b"")?
  assert result.code == 1
  assert rx"cwd".matches(result.stderr)
}

test cleanup_guard_refuses_a_qemu_command_line_naming_a_file_in_the_directory { |ctx|
  let directory = test.temp_dir(ctx, name: "cleanup-guard-cmdline")?
  let target = directory / "recovery"
  let bin = directory / "bin"
  let proc_dir = directory / "proc"
  target.mkdir()?
  bin.mkdir()?
  (proc_dir / "4242").mkdir()?
  h.install_stub(bin, "pgrep", "echo 4242\n")
  (proc_dir / "4242/cwd").symlink(to: p"/tmp")?
  (proc_dir / "4242/cmdline").write(f"qemu-system-x86_64\0-drive\0file={target.display()}/stats.qcow2\0")?
  let config = directory / "conf"
  config.write("recovery_dir=/elsewhere\n")?
  let env: Record = { PATH: h.tool_path(bin), GUARD_PROC_ROOT: proc_dir.display() }
  let result = h.run_script(ctx.xsh_bin, p"deploy/native/cleanup-guard.xsh", [target.display(), config.display()], env, p".", b"")?
  assert result.code == 1
  assert rx"references a file".matches(result.stderr)
}

type WatchdogOutcome = {code: Int, restarts: Int, log: List[Str], consoles: List[Str]}

proc watchdog_run(ctx, statuses: List[Str], max_restarts: Int, consoles: Int) -> WatchdogOutcome {
  let dir = test.temp_dir(ctx, name: "watchdog")?
  let bin = dir / "bin"
  let vm = dir / "vm"
  bin.mkdir()?
  vm.mkdir()?
  var status_text = ""
  for status in statuses {
    status_text += status + "\n"
  }
  (dir / "statuses").write(status_text)?
  (vm / "console.log").write("boot log\n")?
  for index in range(consoles) {
    (vm / f"console.log.crash-{1000 + index}").write("old\n")?
  }
  h.install_stub(bin, "sleep", f"n=$(wc -l < \"{dir.display()}/statuses\"); [ \"$n\" -gt 0 ]\n")
  h.install_stub(bin, "rc-service", f"case \"$2\" in\nstatus) s=$(head -n 1 \"{dir.display()}/statuses\"); tail -n +2 \"{dir.display()}/statuses\" > \"{dir.display()}/rest\"; mv \"{dir.display()}/rest\" \"{dir.display()}/statuses\"; echo \" * status: $s\" ;;\nrestart) echo restart >> \"{dir.display()}/calls\" ;;\nesac\n")
  h.install_stub(bin, "logger", f"shift 2; echo \"$*\" >> \"{dir.display()}/log\"\n")
  h.install_stub(bin, "date", f"echo $((2000 + $(wc -l < \"{dir.display()}/clock\" 2>/dev/null || echo 0))); echo x >> \"{dir.display()}/clock\"\n")
  let env: Record = {
    PATH: h.tool_path(bin),
    WATCHDOG_RECOVERY_DIR: vm.display(),
    WATCHDOG_INTERVAL: "0",
    WATCHDOG_MAX_RESTARTS: f"{max_restarts}",
  }
  let result = h.run_script(ctx.xsh_bin, p"deploy/native/stats-recovery-vm-watchdog.xsh", [], env, p".", b"")?
  let calls = read_lines_or_empty(dir / "calls")
  let log = read_lines_or_empty(dir / "log")
  let crash_consoles: List[Str] = collect {
    for name in tree_entries(vm) {
      yield name when name.starts_with("console.log.crash-")
    }
  }
  return {code: result.code, restarts: calls.len(), log: log, consoles: crash_consoles}
}

test watchdog_leaves_a_started_or_stopped_vm_alone { |ctx|
  let outcome = watchdog_run(ctx, ["started", "stopped", "started"], 3, 0)
  assert outcome.code == 0
  assert outcome.restarts == 0
  assert outcome.log.is_empty()
}

test watchdog_restarts_a_crashed_vm_once_and_keeps_its_console { |ctx|
  let outcome = watchdog_run(ctx, ["crashed", "started", "started"], 3, 0)
  assert outcome.restarts == 1
  assert outcome.consoles.len() == 1
  assert rx"crashed; keeping its console and restarting \(1 of 3".matches(outcome.log[0])
}

test watchdog_stops_after_the_restart_budget_and_logs_give_up_once { |ctx|
  let outcome = watchdog_run(ctx, ["crashed", "crashed", "crashed", "crashed", "crashed"], 2, 0)
  assert outcome.restarts == 2
  let down = [line for line in outcome.log if "leaving it down" in line]
  assert down.len() == 1
}

test watchdog_keeps_only_the_newest_five_crash_consoles { |ctx|
  let outcome = watchdog_run(ctx, ["crashed", "started"], 3, 6)
  assert outcome.consoles.len() == 5
  assert "console.log.crash-2000" in outcome.consoles
  assert "console.log.crash-1000" not in outcome.consoles
}

test native_deploy_check_reads_status_without_building { |ctx|
  let directory = test.temp_dir(ctx, name: "native-check")?
  let bin = directory / "bin"
  let iac_root = directory / "iac"
  let calls = directory / "calls"
  bin.mkdir()?
  (iac_root / "bin").mkdir()?
  h.install_stub(iac_root / "bin", "iac", "printf \"%s\\n\" \"$@\" > \"$CALLS\"\n")
  let env: Record = { PATH: h.tool_path(bin), IAC_ROOT: iac_root.display(), CALLS: calls.display() }
  let result = h.run_script(ctx.xsh_bin, p"deploy/native/deploy.xsh", ["--check"], env, p".", b"")?
  assert result.code == 0, result.stderr
  assert calls.read_text()? == "status\nstats:production\n"
}

test guest_ssh_transport_preserves_command_and_stdin { |ctx|
  let directory = test.temp_dir(ctx, name: "guest-ssh")?
  let bin = directory / "bin"
  let iac_root = directory / "iac"
  bin.mkdir()?
  (iac_root / "bin").mkdir()?
  h.install_stub(iac_root / "bin", "iac", r"""[ "$1" = stats-guest ] || exit 1
exec sh -c "${2#--guest-command=}"
""")
  let env: Record = { PATH: h.tool_path(bin), IAC_ROOT: iac_root.display() }
  let result = h.run_script(ctx.xsh_bin, p"deploy/native/guest-ssh.xsh", ["printf '<%s>\\n' \"$(cat)\""], env, p".", bytes.from_text("agent's configuration $HOME"))?
  assert result.code == 0, result.stderr
  assert result.stdout == "<agent's configuration $HOME>\n"
}

test node_startup_hook_enables_stats_group_read_on_cgroup { |ctx|
  let directory = test.temp_dir(ctx, name: "node-cgroup")?
  let cgroup = directory / "openrc.stats-node.main"
  cgroup.mkdir()?
  let unit_text = p"deploy/node/stats-node.openrc".read_text()?.replace("/sys/fs/cgroup/", with: f"{directory.display()}/")
  let local_unit = directory / "unit.sh"
  local_unit.write(unit_text)?
  let script = r"""
    id() { test "$1" = stats; }
    chgrp() { printf 'group <%s> <%s>\n' "$1" "$2"; }
    chmod() { printf 'mode <%s> <%s>\n' "$1" "$2"; }
    wget() { return 0; }
    RC_SVCNAME=stats-node.main
    . "$1"
    start_post
    """
  let plan = process.command_argv("sh", ["sh", "-c", script, "test", local_unit.display()])
  let out = process.capture(plan)?
  assert out.status.ok, out.stderr.utf8() ?? ""
  assert (out.stdout.utf8() ?? "") == f"group <stats> <{cgroup.display()}>\nmode <0750> <{cgroup.display()}>\n"
}

test agent_openrc_setpriv_variants { |ctx|
  let directory = test.temp_dir(ctx, name: "agent-openrc")?
  for { help, expected } in [
    { help: "--nnp --inh-caps --ambient-caps", expected: "checkpath -d -m 0755 -o stats:stats /run/stats\nuser=stats:stats\n--nnp /usr/local/bin/stats --config /etc/stats/agent.json\n" },
    { help: "--bounding-set --nnp --reuid --regid", expected: "checkpath -d -m 0755 -o stats:stats /run/stats\ntracefs\nuser=\n--bounding-set=-all,+bpf,+perfmon --inh-caps=+bpf,+perfmon --ambient-caps=+bpf,+perfmon --reuid=stats --regid=stats --clear-groups /usr/local/bin/stats --config /etc/stats/agent.json\n" },
  ] {
    let setpriv = directory / "setpriv"
    setpriv.write(f"#!/bin/sh\nprintf '%s\\n' '{help}'\n")?
    setpriv.chmod(0o700)?
    let script = r"""
      . "$1"
      command="$2"
      id() { printf '42\n'; }
      mount() { printf 'tracefs\n'; }
      checkpath() { printf 'checkpath %s\n' "$*"; }
      start_pre
      printf 'user=%s\n' "${command_user:-}"
      printf '%s\n' "$command_args"
      """
    let plan = process.command_argv("sh", ["sh", "-c", script, "sh", p"agent/contrib/openrc/stats".resolve()?.display(), setpriv.display()])
    let out = process.capture(plan)?
    assert out.status.ok, out.stderr.utf8() ?? ""
    assert (out.stdout.utf8() ?? "") == expected
  }
}
