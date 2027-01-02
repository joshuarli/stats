##! Golden pages rendered from captured API responses, plus shared-interface checks.
##! Host and fleet pages render responses built from cloudflare/test/ui/captures; service pages
##! render committed responses recorded once from the reference Node server. Format expectations
##! were recorded once from the reference TypeScript code; tests do not run Node.
use fixtures
use format
use model
use pages

proc pkg_dir() -> Path {
  let here = module.path()?.parent() ?? p"packages/xsh-dashboard"
  here.parent()
}

proc check_csp(text: Str, label: Str) {
  assert text.find("style=") == null, f"{label}: inline style attribute"
  assert text.find("<style") == null, f"{label}: inline style element"
  assert rx"\son[a-z]+=".find(text).is_empty(), f"{label}: inline event handler"
  let script_tag = "<script src=\"/assets/app.js\" defer></script>"
  assert text.find(script_tag) != null, f"{label}: missing external script"
  let without = text.replace(script_tag, with: "")
  assert without.find("<script") == null, f"{label}: extra inline script"
}

proc check_golden(name: Str, capture: Str, target: Str) -> Result[Int, Error] {
  let now = fixtures.now_for(capture)?
  let responses = fixtures.build_responses(capture, target, now)?
  let page = pages.render(target, responses, now)?
  assert page.status == 200
  let body = page.body.utf8()?
  let golden = fp"{pkg_dir()}/fixtures/golden/{name}".read_text()?
  if body != golden {
    test.fail(f"golden mismatch for {name}: rendered {body.byte_len()} bytes, golden {golden.byte_len()} bytes")
  }
  check_csp(body, name)
  Ok(body.byte_len())
}

proc host_id(capture: Str) -> Result[Str, Error] {
  let pkg = pkg_dir()
  let text = fp"{pkg}/../../cloudflare/test/ui/captures/{capture}/capture.json".read_text()?
  let value = json.decode(text)?.require(Map[Any])?
  Ok((value.get("hostId") ?? null).require(Str)?)
}

test fleet_golden_matches_captured_hosts {
  let _ = check_golden("fleet.html", "lisa", "/")?
}

test host_goldens_match_captured_hosts_and_stay_under_budget {
  var largest = 0
  var largest_name = ""
  var total_pages = 0
  let start = time.monotonic()?
  for capture in ["lisa", "m1-max", "sentry", "threadripper"] {
    let id = host_id(capture)?
    for range in ["1h", "24h", "7d"] {
      let target = "/host/" + id + (if range == "1h" { "" } else { "?range=" + range })
      let name = f"host-{capture}-{range}.html"
      let bytes = check_golden(name, capture, target)?
      total_pages = total_pages + 1
      if bytes > largest { largest = bytes; largest_name = name }
    }
  }
  let elapsed_ms = (time.monotonic()? - start) / 1000000
  print f"host goldens: {total_pages} pages, largest {largest_name} {largest} bytes, render {elapsed_ms} ms"
  assert largest < 409600, f"host page exceeds 400 KiB: {largest_name} {largest}"
}

test services_and_service_section_goldens_match_reference_fixtures {
  let _ = check_golden("services.html", "services", "/services")?
  for section in ["overview", "resources", "deploys", "errors", "signals"] {
    let name = f"service-web-{section}.html"
    let target = f"/service/web?section={section}"
    let _ = check_golden(name, "services", target)?
  }
}

test shared_interface_needs_and_needs_after_resolve_targets {
  let now = fixtures.now_for("services")?
  assert pages.needs("/", now)? == ["/api/v1/hosts"]
  assert pages.needs("/services", now)? == ["/api/v1/services"]
  let responses = fixtures.build_responses("lisa", "/", now)?
  assert "/api/v1/hosts" in responses
  assert responses.len() > 1
  let service_targets = pages.needs("/service/web?section=deploys", now)?
  assert "/api/v1/services" in service_targets
  assert "/api/v1/services/web/deployments" in service_targets
  let after = pages.needs_after("/service/web?section=deploys", responses, now)?
  let _ = after
}

test assets_are_self_contained_and_script_is_small {
  let pkg = pkg_dir()
  for name in ["styles.css", "app.js", "llms.txt", "favicon.svg"] {
    let path = pkg / "assets" / name
    assert path.exists()?, f"missing asset {name}"
  }
  let script = (pkg / "assets" / "app.js").read_text()?
  let lines = script.split("\n").len()
  assert lines <= 300, f"app.js has {lines} lines"
  assert script.find("eval(") == null
  assert script.find("innerHTML") == null
  let css = (pkg / "assets" / "styles.css").read_text()?
  assert css.find("@import") == null
  assert css.find("theme-dark") != null
  assert css.find("chart-crosshair") != null
}
