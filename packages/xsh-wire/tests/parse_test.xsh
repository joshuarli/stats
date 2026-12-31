use batch
use parse

test groups_ticks_once {
  let cpu_ticks = parse.ticks("intr 1\ncpu  10 2 3 4 5 6 7 8 9 10\ncpu0 1 2 3 4\n")
  assert cpu_ticks == batch.Cpu(user: 12, system: 16, idle: 4, iowait: 5, steal: 8, total: 45)
  assert parse.ticks("cpu 1 2 3 4") == batch.Cpu(user: 3, system: 3, idle: 4, iowait: 0, steal: 0, total: 10)
  for text in ["", "cpu 1 2 3", "cpu0 1 2 3 4", "cpu 1 2 -3 4", "cpu 9223372036854775807 1 0 0"] { assert parse.ticks(text) == null, text }
}

test counters_are_canonical_and_bounded {
  assert parse.counter("0") == 0 and parse.counter("9223372036854775807") == 9223372036854775807
  for text in ["", "01", "+1", "-1", "1 ", "9223372036854775808", "18446744073709551615"] { assert parse.counter(text) == null, text }
}

test memory_needs_its_four_fields_and_reports_swap_traffic_as_a_pair {
  let meminfo = "MemTotal:  8000 kB\nMemFree: 1 kB\nMemAvailable: 4000 kB\nSwapTotal: 100 kB\nSwapFree: 90 kB\n"
  let whole = parse.mem(meminfo, "pswpin 2\npswpout 3\n", 4096)
  assert whole == batch.Mem(total: 8192000, available: 4096000, swapTotal: 102400, swapFree: 92160, swapIn: 8192, swapOut: 12288, pressure: null)
  for vmstat in ["pswpin 2\n", "pswpin 2\npswpout x\n"] {
    let partial = parse.mem(meminfo, vmstat, 4096)
    assert partial != null and partial.swapIn == null and partial.swapOut == null
  }
  assert parse.mem(meminfo, null, 4096) != null
  assert parse.mem("MemTotal: 8000 kB\n", null, 4096) == null
}

test disks_keep_whole_devices_in_id_order {
  let text = """
   8       1 sda1 1 2 3 4 5 6 7 8 9 10 11
   8       0 sda 100 2 300 4 500 6 700 8 0 1000 1100 1 2 3 4
 253       0 vda 1 2 3 4 5 6 7 8 9 10
 259       0 nvme0n1 1 2 3 4 5 6 7 8 9 x 11
"""
  let found = parse.disks(text, ["sda", "vda", "nvme0n1"])
  assert [entry.id for entry in found] == ["253:0", "8:0"]
  assert found[0].weightedIoMs == null
  assert found[1] == batch.Disk(id: "8:0", name: "sda", reads: 100, readSectors: 300, readMs: 4, writes: 500, writeSectors: 700, writeMs: 8, inFlight: 0, ioMs: 1000, weightedIoMs: 1100)
}

test pressure_reads_hundredths_and_an_optional_full_line {
  let some = "some avg10=1.25 avg60=0.05 avg300=100.00 total=7\n"
  let group = parse.pressure(some)
  assert group == batch.PsiGroup(some10: 125, some60: 5, some300: 10000, total: 7, full10: null, full60: null, full300: null, fullTotal: null)
  let both = parse.pressure(some + "full avg10=0.00 avg60=0.01 avg300=0.10 total=3\n")
  assert both != null and both.full10 == 0 and both.full60 == 1 and both.full300 == 10 and both.fullTotal == 3
  for text in ["", "full avg10=0.00 avg60=0.01 avg300=0.10 total=3\n", some + "junk\n"] { assert parse.pressure(text) == null, text }
}

test mounts_report_each_device_once_by_its_first_path {
  let text = """
/dev/sda2 /var ext4 rw 0 0
/dev/sda2 / ext4 rw 0 0
/dev/sdb1 /mnt/a\\040b xfs rw 0 0
proc /proc proc rw 0 0
tmpfs /run tmpfs rw 0 0
tmpfs /dev/shm tmpfs rw 0 0
"""
  assert parse.mounts(text, false) == [parse.Mount(path: "/", type: "ext4"), parse.Mount(path: "/mnt/a b", type: "xfs")]
  assert [mount.path for mount in parse.mounts(text, true)] == ["/", "/dev/shm", "/mnt/a b", "/run"]
}

test host_facts_come_from_their_files {
  assert parse.os_name("NAME=Alpine\nPRETTY_NAME=\"Alpine Linux v3.25\"\n") == "Alpine Linux v3.25"
  assert parse.os_name("NAME='Void'\nPRETTY_NAME=\n") == "Void"
  assert parse.os_name("ID=x\n") == null
  let thread = "processor : 0\nmodel name : AMD  Ryzen\nphysical id : 0\ncore id : 0\n"
  let twin = "processor : 1\nmodel name : AMD  Ryzen\nphysical id : 0\ncore id : 0\n"
  assert parse.cpu_info(thread + "\n" + twin, 5000) == batch.CpuInfo(model: "AMD Ryzen", threads: 2, cores: 1, sockets: 1, maxMhz: 5000)
  assert parse.cpu_info("processor : 0\nHardware : BCM2835\n", null) == batch.CpuInfo(model: "BCM2835", threads: 1, cores: null, sockets: null, maxMhz: null)
  assert parse.cpu_info("model name : x\n", null) == null
}

test cgroup_accounting_refuses_a_line_it_does_not_understand {
  assert parse.cpu_usage("usage_usec 12\nuser_usec 3\n") == 12 and parse.cpu_usage("user_usec 3\n") == null
  let devices = parse.device_io("8:0 rbytes=1 wbytes=2 rios=3 wios=4 dbytes=0 dios=0\n\n253:0 rbytes=10 wbytes=20 rios=30 wios=40\n")
  assert devices != null
  let total = parse.total_io(devices, ["253:0"])
  assert total.read_bytes == 1 and total.write_bytes == 2 and total.reads == 3 and total.writes == 4
  assert parse.total_io(devices, []).write_bytes == 22
  for text in ["8:0 rbytes=1\n", "x rbytes=1 wbytes=2 rios=3 wios=4\n", "8:0 rbytes=1 rbytes=1 wbytes=2 rios=3 wios=4\n", "8:0 rbytes=1 wbytes=2 rios=3 wios=-4\n"] {
    assert parse.device_io(text) == null, text
  }
}

test units_name_their_cgroup {
  let known: Map[Str] = {
    "nginx.service": "system.slice/nginx.service",
    "getty@tty1.service": "system.slice/system-getty.slice/getty@tty1.service",
    "libpod-1.scope": "machine.slice/libpod-1.scope",
    "docker-1.scope": "system.slice/docker-1.scope",
    "a-b.slice": "a.slice/a-b.slice",
    "openrc.sshd": "openrc.sshd",
  }
  for {key, value} in known { assert parse.unit_cgroup(key) == value, key }
  for unit in ["", "nginx", "../x.service", ".service", "@a.service", "a@b@c.service", "openrc.", "a--b.slice", "a/b.scope"] {
    assert parse.unit_cgroup(unit) == null, unit
  }
}
