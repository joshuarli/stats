##! Query-parameter rendering, zoom links and failed-read presentation.
use fixtures
use model
use pages

test fleet_sort_and_range_query_parameters {
  let now = fixtures.now_for("lisa")?
  let target = "/?range=24h&sort=cpu&dir=desc"
  let responses = fixtures.build_responses("lisa", target, now)?
  let page = pages.render(target, responses, now)?
  assert page.status == 200
  let text = page.body.utf8()?
  assert text.find("range=24h") != null
  assert text.find("sort=cpu") != null
  assert text.find("aria-sort=\"descending\"") != null
  var has_range_history = false
  for key in responses.keys() {
    if key.find("/history?range=24h&kinds=summary,disks,nets,filesystems") != null { has_range_history = true }
  }
  assert has_range_history
}

test host_zoom_query_renders_links_and_window {
  let now = fixtures.now_for("lisa")?
  let target = "/host/h_d946caf774abe8e4d36428c8f43e40ff?from=1793830000000&to=1793831000000"
  let responses = fixtures.build_responses("lisa", target, now)?
  let page = pages.render(target, responses, now)?
  assert page.status == 200
  let text = page.body.utf8()?
  assert text.find("window zoomed") != null
  assert text.find("Reset") != null
  assert text.find("Back to live") != null
  var zoomed_history = false
  for key in responses.keys() {
    if key.find("history?from=1793830000000&to=1793831000000&kinds=summary,disks,nets,filesystems,block&volume=1") != null { zoomed_history = true }
  }
  assert zoomed_history
}

test host_failed_history_shows_error_beside_host_facts {
  let now = fixtures.now_for("lisa")?
  let target = "/host/h_d946caf774abe8e4d36428c8f43e40ff"
  var responses = fixtures.build_responses("lisa", target, now)?
  let history_target = "/api/v1/hosts/h_d946caf774abe8e4d36428c8f43e40ff/history?range=1h&kinds=summary,disks,nets,filesystems,block&volume=1"
  let paused_body = bytes.from_text(r"""{"error":{"code":"maintenance","message":"paused"}}""")?
  responses[history_target] = model.ApiResponse(status: 503, media: "application/json", body: paused_body)
  let page = pages.render(target, responses, now)?
  let text = page.body.utf8()?
  assert text.find("Telemetry could not be loaded") != null
  assert text.find("The telemetry service is not configured correctly.") != null
  assert text.find("lisa") != null
  assert text.find("Host information") != null
  assert text.find("kernel 7.3.1-0-stable") != null
}

test service_resolved_issue_filter_and_occurrence_failure {
  let now = fixtures.now_for("services")?
  let resolved = "/service/web?section=errors&issues=resolved"
  let resolved_responses = fixtures.build_responses("services", resolved, now)?
  let resolved_page = pages.render(resolved, resolved_responses, now)?
  assert resolved_page.status == 200
  assert resolved_page.body.utf8()?.find("No resolved issues with occurrences in the last 7 days.") != null
  let target = "/service/web?section=errors"
  var responses = fixtures.build_responses("services", target, now)?
  for key in responses.keys() {
    if key.find("/occurrences?") != null {
      let down_body = bytes.from_text(r"""{"error":{"code":"unavailable","message":"down"}}""")?
      responses[key] = model.ApiResponse(status: 503, media: "application/json", body: down_body)
    }
  }
  let page = pages.render(target, responses, now)?
  let text = page.body.utf8()?
  assert text.find("AnalyticsSQLAPIError") != null
  assert text.find("The observability collector is unavailable (503)") != null
  assert text.find("data-issue-action") != null
  assert text.find("data-issue-feedback") != null
}

test host_page_lists_cgroup_services_from_recorded_fixture {
  let now = fixtures.now_for("services")?
  let target = "/host/h_60d8dcf274c9a1dd602cfafd7ec145dd?range=1h"
  let responses = fixtures.build_responses("services", target, now)?
  let page = pages.render(target, responses, now)?
  assert page.status == 200
  let text = page.body.utf8()?
  assert text.find("Resource use by service") != null
  assert text.find("web-1") != null
  assert text.find("CPU now") != null
}

test unknown_target_is_a_not_found_page {
  let now = fixtures.now_for("lisa")?
  assert pages.needs("/nope", now)? == []
  let page = pages.render("/nope", {}, now)?
  assert page.status == 404
  assert page.body.utf8()?.find("Page not found") != null
}
