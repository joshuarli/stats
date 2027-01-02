##! One escaping helper covers HTML text, attributes and SVG telemetry values.
use charts
use format
use fixtures
use html
use metrics
use model
use pages
use render_common
use routes

proc package_dir() -> Path {
  let here = module.path()?.parent() ?? p"packages/xsh-dashboard"
  here.parent()
}

test escape_helper_handles_every_delimiter {
  let raw = "<img src=x onerror=\"alert('x')&\">"
  assert html.escape(raw) == "&lt;img src=x onerror=&quot;alert(&#39;x&#39;)&amp;&quot;&gt;"
}

test hostile_host_name_and_system_text_are_escaped_in_page {
  let now = fixtures.now_for("lisa")?
  let target = "/host/h_d946caf774abe8e4d36428c8f43e40ff"
  var responses = fixtures.build_responses("lisa", target, now)?
  let hostile_name = "\"><script>alert('host')</script><img src=x onerror='boom'>"
  let encoded_name = json.encode(hostile_name)?
  let hosts_body = f"""{{\"hosts\":[{{\"hostId\":\"h_d946caf774abe8e4d36428c8f43e40ff\",\"name\":{encoded_name},\"createdAtMs\":1,\"revoked\":false,\"lastReceivedAtMs\":{now - 1000},\"online\":true}}]}}"""
  let hosts_bytes = bytes.from_text(hosts_body)?
  responses["/api/v1/hosts"] = model.ApiResponse(status: 200, media: "application/json", body: hosts_bytes)
  let system_target = "/api/v1/hosts/h_d946caf774abe8e4d36428c8f43e40ff/system"
  let hostile_system = r"""{"hostId":"h_d946caf774abe8e4d36428c8f43e40ff","reportedAtMs":1,"system":{"agent":"<script>a</script>","hostname":"<img src=x onerror=1>","os":"<b>os</b>","kernel":"<svg onload=1>","arch":"arm64","cpu":{"threads":8,"model":"<script>m</script>"}}}"""
  let system_bytes = bytes.from_text(hostile_system)?
  responses[system_target] = model.ApiResponse(status: 200, media: "application/json", body: system_bytes)
  let page = pages.render(target, responses, now)?
  let text = page.body.utf8()?
  assert text.find("<script>alert") == null
  assert text.find("<img src=x") == null
  assert text.find("<b>os</b>") == null
  assert text.find("<svg onload=1>") == null
  assert text.find("&lt;script&gt;") != null
  assert text.find("&lt;img src=x onerror=1&gt;") != null
  assert text.find("&lt;b&gt;os&lt;/b&gt;") != null
  assert text.find("&lt;svg onload=1&gt;") != null
}

test hostile_labels_and_error_messages_are_escaped_in_svg_and_notices {
  let hostile = "\"><script>alert('label')</script><img src=x onerror=1>"
  let spec = charts.ChartSpec(key: "x", label: hostile, aria: hostile, times: [0, 1000], series: [charts.ChartSeries(label: hostile, color: "blue", values: [1.0, 2.0], scored: true, dashed: false, mirror: false, join_gaps: false)], format: .Count, limits: null, min: 0.0, max: null, area: false, time_axis: true, show_stats: true, events: [], from_ms: 0, to_ms: 1000, min_zoom_ms: 30000)
  let chart = charts.render_chart(spec)
  assert chart.find("<script>alert") == null
  assert chart.find("<img src=x") == null
  assert chart.find("&lt;script&gt;") != null
  let error_html = render_common.error_state("Telemetry could not be loaded", hostile)
  assert error_html.find("<script>alert") == null
  assert error_html.find("&lt;script&gt;") != null
  let notice_html = render_common.notice("warn", hostile)
  assert notice_html.find("<script>alert") == null
  assert notice_html.find("&lt;script&gt;") != null
}
