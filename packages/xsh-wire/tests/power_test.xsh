use power

proc entry(root: Path, name: Str, files: Map[Str]) [fs, error] -> Result[Unit, Error] {
  fp"{root}/{name}".mkdir(parents: true)?
  for {key, value} in files { fp"{root}/{name}/{key}".write(value)? }
}

proc package(root: Path, zone: Str, energy: Int) [fs, error] -> Result[Unit, Error] {
  let label = if zone.ends_with(":1") { "package-1\n" } else { "package-0\n" }
  entry(root, zone, {name: label, energy_uj: f"{energy}\n", max_energy_range_uj: "1000000\n"})
}

test package_energy_starts_again_after_a_wrap_or_a_changed_set { |ctx|
  let root = test.temp_dir(ctx, name: "power-packages")?
  let none = root / "missing"
  package(root, "intel-rapl:0", 999900)?
  entry(root, "intel-rapl:0:0", {name: "core", energy_uj: "999999", max_energy_range_uj: "1000000"})?
  var now = power.measure(power.NONE, root, none)
  assert now.power?.cpuNj == 0
  package(root, "intel-rapl:0", 999950)?
  now = power.measure(now.state, root, none)
  assert now.power?.cpuNj == 50000
  package(root, "intel-rapl:0", 10)?
  now = power.measure(now.state, root, none)
  assert now.power == null
  package(root, "intel-rapl:0", 20)?
  now = power.measure(now.state, root, none)
  assert now.power?.cpuNj == 10000
  package(root, "intel-rapl:1", 200)?
  now = power.measure(now.state, root, none)
  assert now.power == null
  package(root, "intel-rapl:0", 30)?
  package(root, "intel-rapl:1", 210)?
  now = power.measure(now.state, root, none)
  assert now.power?.cpuNj == 20000
  fp"{root}/intel-rapl:1/energy_uj".remove()?
  now = power.measure(now.state, root, none)
  assert now.power == null
  package(root, "intel-rapl:1", 220)?
  now = power.measure(now.state, root, none)
  assert now.power?.cpuNj == 0
  package(root, "intel-rapl-mmio:0", 50)?
  assert power.measure(now.state, root, none).power == null
}

test batteries_count_only_while_discharging { |ctx|
  let root = test.temp_dir(ctx, name: "power-batteries")?
  let none = root / "missing"
  entry(root, "AC", {type: "Mains\n"})?
  entry(root, "BAT0", {type: "Battery\n", status: "Charging\n", power_now: "30000000\n"})?
  var now = power.measure(power.NONE, none, root)
  assert now.power == null
  entry(root, "BAT0", {status: "Discharging\n"})?
  now = power.measure(now.state, none, root)
  assert now.power == null
  now = power.measure(now.state, none, root)
  assert now.power?.batteryMwSum == 60000 and now.power?.batteryReadings == 2 and now.power?.cpuNj == null
  fp"{root}/BAT0/power_now".remove()?
  entry(root, "BAT0", {current_now: "2000000", voltage_now: "12000000"})?
  now = power.measure(now.state, none, root)
  assert now.power?.batteryMwSum == 84000
  entry(root, "BAT0", {current_now: "18446744073709551615"})?
  now = power.measure(now.state, none, root)
  assert now.power == null
  entry(root, "BAT0", {status: "Full"})?
  assert power.measure(now.state, none, root).power == null
}
