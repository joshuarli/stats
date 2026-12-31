use batch
use services

proc put(path: Path, text: Str) [fs, error] -> Result[Unit, Error] {
  path.parent().mkdir(parents: true)?
  path.write(text)?
}

pure named(name: Str) -> services.ServiceCgroup { services.ServiceCgroup(name:, cgroup: f"system.slice/{name}.service") }

pure usage(name: Str, cpu_usec: Int) -> batch.Service {
  batch.Service(
    name:, unavailable: null, cpuUsec: cpu_usec, memoryCurrent: null, memoryPeak: null, ioReadBytes: null, ioWriteBytes: null, ioReads: null, ioWrites: null,
  )
}

test missing_accounting_is_never_reported_as_zero { |ctx|
  let root = test.temp_dir(ctx, name: "cgroup")?
  let wanted = [named("web"), named("db"), named("gone")]
  assert services.measure(wanted, root, root) == null
  put(fp"{root}/cgroup.controllers", "cpuset cpu io memory pids\n")?
  let web = fp"{root}/system.slice/web.service"
  put(fp"{web}/cpu.stat", "usage_usec 5000\nuser_usec 4000\n")?
  put(fp"{web}/memory.current", "1048576\n")?
  put(fp"{web}/memory.peak", "2097152\n")?
  put(fp"{web}/io.stat", "")?
  put(fp"{root}/system.slice/db.service/cpu.stat", "usage_usec 7\n")?
  let found = services.measure(wanted, root, root)
  assert found != null and found.len() == 3
  assert found[0] == {...usage("web", 5000), memoryCurrent: 1048576, memoryPeak: 2097152, ioReadBytes: 0, ioWriteBytes: 0, ioReads: 0, ioWrites: 0}
  assert found[1] == usage("db", 7)
  assert found[2] == {...usage("gone", 0), cpuUsec: null, unavailable: true}
}

test stacked_devices_are_counted_once { |ctx|
  let root = test.temp_dir(ctx, name: "io-topology")?
  let blocks = fp"{root}/block"
  for id in ["8:0", "8:16", "253:0", "253:1"] { fp"{blocks}/{id}/holders".mkdir(parents: true)? }
  put(fp"{blocks}/8:0/holders/dm-0/dev", "253:0\n")?
  put(fp"{blocks}/8:16/holders/dm-0/dev", "253:0\n")?
  put(fp"{blocks}/253:0/holders/dm-1/dev", "253:1\n")?
  put(fp"{root}/cgroup.controllers", "io\n")?
  let web = fp"{root}/system.slice/web.service"
  put(fp"{web}/cpu.stat", "usage_usec 1\n")?
  let all = "8:0 rbytes=100 wbytes=200 rios=1 wios=2\n8:16 rbytes=300 wbytes=400 rios=3 wios=4\n253:1 rbytes=400 wbytes=600 rios=4 wios=6\n"
  let counted: batch.Service = {...usage("web", 1), ioReadBytes: 400, ioWriteBytes: 600, ioReads: 4, ioWrites: 6}
  for text in [all, "253:1 rbytes=400 wbytes=600 rios=4 wios=6\n"] {
    put(fp"{web}/io.stat", text)?
    assert (services.measure([named("web")], root, blocks) ?? []) == [counted], text
  }
  put(fp"{web}/io.stat", all)?
  fp"{blocks}/253:0/holders/dm-1/dev".remove()?
  assert (services.measure([named("web")], root, blocks) ?? []) == [usage("web", 1)]
}
