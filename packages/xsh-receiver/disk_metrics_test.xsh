use disk_metrics

type Case = {before: List[disk_metrics.Disk]?, after: List[disk_metrics.Disk]?, expected: Str}

test disk_deltas_match_node_and_real_fixtures [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/disk_metrics_test/deltas.json".read_text()?)?.require(List[Case])?
  assert cases.len() > 50
  for item in cases { assert disk_metrics.delta(item.before, item.after)? == item.expected }
}

test validated_disks_refuse_invalid_data {
  let raw = json.decode("""[{"id":"8:0","name":"sda","reads":"0","readSectors":"18446744073709551615","writes":"1","writeSectors":"2","inFlight":"3"}]""")?
  let disks = raw.require_exact(List[disk_metrics.Disk])?
  let fields = raw.require(List[Record])?
  assert disk_metrics.valid(disks, fields)
  for input in [
    """[{"id":"8:0","name":"sda","reads":"18446744073709551616","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:0","name":"sda","reads":"01","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:0","name":"sda","reads":"-1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"08:0","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"4096:0","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:1048576","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:0","name":"bad/name","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
    """[{"id":"8:0","name":"sda","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"},{"id":"8:0","name":"sdb","reads":"1","readSectors":"1","writes":"1","writeSectors":"1"}]""",
  ] {
    let value = json.decode(input)?
    let invalid = value.require_exact(List[disk_metrics.Disk])?
    assert !disk_metrics.valid(invalid, value.require()?)
    assert disk_metrics.delta(invalid, invalid) is Err(_)
  }
}

test disk_optional_nulls_are_not_absence {
  let raw = r"""[[{"id":"8:0","name":"sda","reads":"1","readSectors":"2","writes":"3","writeSectors":"4","ioMs":null}],[{"id":"8:0","name":"sda","reads":"1","readSectors":"2","writes":"3","writeSectors":"4","readMs":null}],[{"id":"8:0","name":"sda","reads":"1","readSectors":"2","writes":"3","writeSectors":"4","writeMs":null}],[{"id":"8:0","name":"sda","reads":"1","readSectors":"2","writes":"3","writeSectors":"4","weightedIoMs":null}],[{"id":"8:0","name":"sda","reads":"1","readSectors":"2","writes":"3","writeSectors":"4","inFlight":null}]]"""
  for item in json.decode(raw)?.require(List[Any])? {
    assert !disk_metrics.valid(item.require_exact()?, item.require()?)
  }
}

test disk_limit_and_boundary_id [error] {
  let rows = [f"""{{"id":"4095:{1048559 + i}","name":"d","reads":"0","readSectors":"0","writes":"0","writeSectors":"0"}}""" for i in range(17)]
  let raw = json.decode("[" + rows.join(",") + "]")?
  let disks = raw.require_exact(List[disk_metrics.Disk])?
  let fields = raw.require(List[Record])?
  assert disk_metrics.valid(disks[..16], fields[..16])
  assert !disk_metrics.valid(disks, fields)
  assert disk_metrics.delta(disks, disks) is Err(_)
  assert disk_metrics.canonical(disks) is Err(_)
}

type CanonicalCase = {values: List[disk_metrics.Disk], expected: Str}

test disk_canonical_matches_node_all_shapes_and_u64 [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/disk_metrics_test/canonical.json".read_text()?)?.require(List[CanonicalCase])?
  assert cases.len() == 33
  for item in cases { assert disk_metrics.canonical(item.values)? == item.expected }
}

test disk_canonical_rejects_invalid_values {
  let raw = json.decode("""[{"id":"8:0","name":"sda","reads":"18446744073709551616","readSectors":"1","writes":"1","writeSectors":"1"}]""")?
  assert disk_metrics.canonical(raw.require_exact()?) is Err(_)
}
