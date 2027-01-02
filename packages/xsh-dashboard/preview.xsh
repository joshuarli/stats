##! Render captured pages with their frozen clocks into a preview directory.
use fixtures
use pages

proc copy_assets(out: Path) -> Result[Unit, Error] {
  let here = module.path()?.parent() ?? p"packages/xsh-dashboard"
  let assets_src = here / "assets"
  let assets_dst = out / "assets"
  assets_dst.mkdir()?
  for entry in fs.children(assets_src)? {
    if entry.kind != "file" { continue }
    let target = assets_dst / entry.name
    target.write_atomic(entry.path.read_bytes()?)?
  }
  let llms = assets_src / "llms.txt"
  if llms.exists()? {
    let text = llms.read_text()?
    (out / "llms.txt").write_atomic(text)?
  }
  Ok(())
}

proc write_page(out: Path, relative: Str, capture: Str, target: Str, now_ms: Int) -> Result[Unit, Error] {
  if out.display() == "" { fail "preview directory must not be empty" }
  let responses = fixtures.build_responses(capture, target, now_ms)?
  let page = pages.render(target, responses, now_ms)?
  let path = out / relative
  path.parent().mkdir()?
  let text = page.body.utf8()?
  path.write_atomic(text)?
  Ok(())
}

proc host_capture_id(name: Str) -> Result[Str, Error] {
  let root = repo_root_for_preview()
  let text = fp"{root}/cloudflare/test/ui/captures/{name}/capture.json".read_text()?
  let value = json.decode(text)?.require(Map[Any])?
  let raw = value.get("hostId")?
  Ok(raw.require(Str)?)
}

proc repo_root_for_preview() -> Path {
  let here = module.path()?.parent() ?? p"packages/xsh-dashboard"
  here.parent().parent()
}

cli main(out: Path) {
  out.mkdir()?
  copy_assets(out)?
  let root = repo_root_for_preview()
  let captures = fp"{root}/cloudflare/test/ui/captures"
  var links: List[Str] = []
  for capture in ["lisa", "m1-max", "sentry", "threadripper"] {
    let host_id = host_capture_id(capture)?
    let now = fixtures.now_for(capture)?
    if capture == "lisa" {
      write_page(out, "index.html", capture, "/", now)?
    }
    write_page(out, f"host/{host_id}/index.html", capture, f"/host/{host_id}", now)?
    write_page(out, f"host/{capture}-1h.html", capture, f"/host/{host_id}", now)?
    for range in ["24h", "7d"] {
      let target = f"/host/{host_id}?range={range}"
      let file = f"host/{capture}-{range}.html"
      write_page(out, file, capture, target, now)?
      links += [f"<li><a href=\"{file}\">{capture} {range}</a></li>"]
    }
    links += [f"<li><a href=\"host/{capture}-1h.html\">{capture} 1h</a></li>"]
  }
  let service_now = fixtures.now_for("services")?
  write_page(out, "services.html", "services", "/services", service_now)?
  write_page(out, "services/index.html", "services", "/services", service_now)?
  write_page(out, "service/web/index.html", "services", "/service/web?section=overview", service_now)?
  for section in ["overview", "resources", "deploys", "errors", "signals"] {
    let target = f"/service/web?section={section}"
    let file = if section == "overview" { "service-web.html" } else { f"service-web-{section}.html" }
    write_page(out, file, "services", target, service_now)?
    links += [f"<li><a href=\"{file}\">service web {section}</a></li>"]
  }
  let listing = "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><link rel=\"stylesheet\" href=\"/assets/styles.css\"><title>Preview pages</title></head><body><main class=\"content\"><h1>Preview pages</h1><ul>" + links.join("") + "<li><a href=\"index.html\">hosts</a></li><li><a href=\"services.html\">services</a></li><li><a href=\"service-web.html\">service web overview</a></li></ul></main></body></html>"
  (out / "preview.html").write_atomic(listing)?
  print "preview rendered"
  exit 0
}
