use probes

const NOW = 1793510460000

pure observation(status: Int, body: Str) -> probes.Observation {
  probes.Observation(httpStatus: status, body: bytes.from_text(body), complete: true, failure: null)
}

test health_bodies_with_missing_fields_are_invalid_not_faults {
  for body in [
    r"""{"ok":true}""",
    r"""{"service":"web"}""",
    r"""{"status":"ok"}""",
    r"""{"status":"ok","service":"web"}""",
    r"""{"status":"ok","service":"web","checks":[]}""",
    r"""{"status":"ok","service":"web","checks":null}""",
    r"""{"status":"ok","service":"web","checks":{"a":{}}}""",
    r"""{"status":"ok","service":"web","checks":{"a":null}}""",
    r"""{"status":"ok","service":"web","checks":{"a":{"status":"ok","ms":null}}}""",
    r"""{"status":"ok","service":"web","checks":{"a":{"status":"ok","detail":null}}}""",
    r"""{"status":"ok","service":"web","release":null,"checks":{}}"""
  ] {
    assert probes.decode_health_text(body, "web") == null
    let result = probes.evaluate_probe("web", observation(200, body), 5, NOW)
    assert result.status == "down" and result.reason == "invalid body"
    assert result.checks.is_empty()
  }
  let ok = probes.evaluate_probe("web", observation(200, r"""{"status":"ok","service":"web","checks":{}}"""), 5, NOW)
  assert ok.status == "ok" and ok.reason == null
  let degraded = probes.decode_health_text(r"""{"status":"degraded","service":"web","checks":{"b":{"status":"down"},"a":{"status":"ok"}}}""", "web")
  if let value = degraded {
    assert value.status == "degraded" and value.checks.len() == 1 and value.checks[0].name == "b"
  } else { test.fail("expected degraded health body") }
}
