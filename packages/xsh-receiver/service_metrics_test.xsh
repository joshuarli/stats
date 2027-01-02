use service_metrics

type Case = {before: List[service_metrics.Service]?, after: List[service_metrics.Service]?, expected: Str?}

test service_deltas_match_node [fs, error] {
  let cases = json.decode(p"packages/xsh-receiver/fixtures/node/service_metrics_test/cases.json".read_text()?)?.require(List[Case])?
  assert cases.len() > 20
  for item in cases { assert service_metrics.compute(item.before, item.after)? == item.expected }
}

test valid_services_reject_invalid_values_and_nulls {
  let texts = [
    """[{"name":"alpha","cpuUsec":"18446744073709551615","memoryCurrent":"0","memoryPeak":"1","ioReadBytes":"1","ioWriteBytes":"2","ioReads":"3","ioWrites":"4"},{"name":"beta","unavailable":true}]""",
    """[{"name":"alpha","cpuUsec":"0"}]""",
  ]
  for text in texts {
    let raw = json.decode(text)?
    assert service_metrics.valid(raw.require_exact()?, raw.require()?)
  }
  for text in [
    """[{"name":"Alpha","cpuUsec":"0"}]""", """[{"name":"alpha","cpuUsec":"01"}]""",
    """[{"name":"alpha","cpuUsec":"18446744073709551616"}]""", """[{"name":"alpha","cpuUsec":"0","memoryPeak":"1"}]""",
    """[{"name":"alpha","cpuUsec":"0","ioReadBytes":"1"}]""", """[{"name":"alpha","cpuUsec":"0","ioReads":null}]""",
    """[{"name":"alpha","unavailable":false}]""", """[{"name":"alpha","unavailable":true,"cpuUsec":"0"}]""",
    """[{"name":"alpha","cpuUsec":null}]""", """[{"name":"alpha","cpuUsec":"0","memoryCurrent":null}]""",
    """[{"name":"alpha","cpuUsec":"0","unavailable":null}]""", """[{"name":"alpha","cpuUsec":"0","memoryPeak":null}]""",
    """[{"name":"alpha","cpuUsec":"0","ioReadBytes":null,"ioWriteBytes":null,"ioReads":null,"ioWrites":null}]""",
    """[{"name":"alpha","cpuUsec":"0"},{"name":"alpha","cpuUsec":"1"}]""",
  ] {
    let raw = json.decode(text)?
    let values = raw.require_exact(List[service_metrics.Service])?
    assert !service_metrics.valid(values, raw.require()?)
  }
}

test invalid_decoded_service_lists_fail_closed [error] {
  for text in [
    """[{"name":"Alpha","cpuUsec":"0"}]""",
    """[{"name":"alpha","cpuUsec":"18446744073709551616"}]""",
    """[{"name":"alpha","cpuUsec":"0","ioReadBytes":"1"}]""",
    """[{"name":"alpha","unavailable":true,"cpuUsec":"0"}]""",
    """[{"name":"alpha","cpuUsec":"0"},{"name":"alpha","cpuUsec":"1"}]""",
  ] {
    let values = json.decode(text)?.require_exact(List[service_metrics.Service])?
    assert service_metrics.compute(values, values) is Err(_)
    assert service_metrics.compute(values, null) is Err(_)
  }
  let rows = [f"""{{"name":"svc-{i}","cpuUsec":"0"}}""" for i in range(17)]
  let raw = json.decode("[" + rows.join(",") + "]")?
  let values = raw.require_exact(List[service_metrics.Service])?
  let fields = raw.require(List[Record])?
  assert service_metrics.valid(values[..16], fields[..16])
  assert !service_metrics.valid(values, fields)
  assert service_metrics.compute(values, values) is Err(_)
}
