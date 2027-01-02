##! Server-rendered Stats dashboard pages over captured API responses.
use html
use model
use render_common
use render_fleet
use render_host
use render_service
use render_services
use routes

## One API response body with status and media type.
export type ApiResponse = model.ApiResponse
## One rendered page response.
export type Page = model.Page

proc not_found_page(target: Str, now_ms: Int) -> Result[Page, Error] {
  let body = [render_common.page_header("Page not found", "", "", ""), render_common.empty_state("Page not found", "This page does not exist.", "")]
  Ok(render_common.html_page(404, render_common.page_shell("Page not found", "hosts", target, body, now_ms)))
}

proc valid_host_id(id: Str) -> Bool {
  rx"\Ah_[0-9a-f]{32}\z".matches(id)
}

proc valid_service_name(name: Str) -> Bool {
  rx"\A[a-z][a-z0-9-]{0,31}\z".matches(name)
}

## API GET targets the page needs before rendering.
export proc needs(target: Str, now_ms: Int) -> Result[List[Str], Error] {
  let parsed = routes.parse_target(target)?
  let path = parsed.path
  let params = parsed.params
  if path == "/" { return Ok(["/api/v1/hosts"]) }
  if path.starts_with("/host/") {
    let host_id = path[6..]
    if !valid_host_id(host_id) { return Ok([]) }
    return Ok([
      "/api/v1/hosts",
      render_host.history_target(host_id, params),
      render_host.system_target(host_id),
      "/api/v1/services",
      render_host.resources_target(host_id, params, now_ms)
    ])
  }
  if path == "/services" { return Ok(["/api/v1/services"]) }
  if path.starts_with("/service/") {
    let name = path[9..]
    if !valid_service_name(name) { return Ok([]) }
    let section = render_service.section_of(params)
    var targets: List[Str] = ["/api/v1/services"]
    if section == "overview" or section == "signals" {
      targets += [render_services.service_summary_target(name, params, now_ms)]
    } else if section == "resources" {
      targets += ["/api/v1/hosts"]
    } else if section == "deploys" {
      targets += [f"/api/v1/services/{name}/deployments", render_service.deploy_issues_target(name)]
    } else if section == "errors" {
      targets += [render_service.issues_target(name, params, 100)]
    }
    return Ok(targets)
  }
  Ok([])
}

## Further targets after earlier responses are known, at most one round.
export proc needs_after(target: Str, responses: Map[ApiResponse], now_ms: Int) -> Result[List[Str], Error] {
  let parsed = routes.parse_target(target)?
  let path = parsed.path
  let params = parsed.params
  if path == "/" {
    let response = model.lookup(responses, "/api/v1/hosts")
    match response {
      Ok(found) => {
        match model.read_hosts(found) {
          Ok(hosts) => {
            let ids = render_fleet.needed_host_ids(hosts, params)
            let tail = routes.history_query(params)
            var targets: List[Str] = []
            for id in ids {
              targets += [f"/api/v1/hosts/{id}/history?{tail}&kinds=summary,disks,nets,filesystems"]
              targets += [f"/api/v1/hosts/{id}/system"]
            }
            return Ok(targets)
          }
          Err(_) => { return Ok([]) }
        }
      }
      Err(_) => { return Ok([]) }
    }
  }
  if path == "/services" {
    match model.lookup(responses, "/api/v1/services") {
      Ok(found) => {
        match model.read_services(found) {
          Ok(services) => { return Ok(render_services.services_round2_targets(services, params, now_ms)) }
          Err(_) => { return Ok([]) }
        }
      }
      Err(_) => { return Ok([]) }
    }
  }
  if path.starts_with("/service/") {
    let name = path[9..]
    if !valid_service_name(name) { return Ok([]) }
    let section = render_service.section_of(params)
    var service: model.Service? = null
    match model.lookup(responses, "/api/v1/services") {
      Ok(found) => {
        match model.read_services(found) {
          Ok(services) => { for entry in services { if entry.name == name { service = entry } } }
          Err(_) => {}
        }
      }
      Err(_) => {}
    }
    var targets: List[Str] = []
    if section == "overview" {
      let summary_target = render_services.service_summary_target(name, params, now_ms)
      match model.lookup(responses, summary_target) {
        Ok(found) => {
          match model.read_application_summary(found) {
            Ok(summary) => { targets += [render_service.events_target(name, summary)] }
            Err(_) => {}
          }
        }
        Err(_) => {}
      }
      if service != null and service?.healthUrl != null {
        targets += [render_services.service_health_target(name, params, now_ms)]
      }
    } else if section == "resources" {
      if service != null {
        let actual = service ?? model.Service(name: name, hostIds: [], healthUrl: null, unit: null, lifecycle: "continuous", createdAtMs: 0, expectedProducers: null, latestStatus: null, latestDeployment: null, health: null)
        if actual.healthUrl != null { targets += [render_services.service_health_target(name, params, now_ms)] }
        let bounds = routes.window_bounds(routes.range_of(params), routes.zoom_of(params), now_ms)
        for host_id in actual.hostIds { targets += [f"/api/v1/hosts/{host_id}/services?fromMs={bounds.fromMs}&toMs={bounds.toMs}"] }
      }
    } else if section == "deploys" {
      match model.lookup(responses, f"/api/v1/services/{name}/deployments") {
        Ok(found) => {
          match model.read_deployments(found, name) {
            Ok(history) => {
              let selected = render_service.selected_deployment(params, history)
              if let id = selected {
                targets += [render_service.comparison_target(name, id, routes.range_of(params))]
              }
            }
            Err(_) => {}
          }
        }
        Err(_) => {}
      }
    } else if section == "errors" {
      let issues_target = render_service.issues_target(name, params, 100)
      match model.lookup(responses, issues_target) {
        Ok(found) => {
          match model.read_issues(found) {
            Ok(page) => {
              let selected = render_service.selected_issue(params, page)
              if let id = selected { targets += [render_service.occurrences_target(name, id)] }
            }
            Err(_) => {}
          }
        }
        Err(_) => {}
      }
    }
    return Ok(targets)
  }
  Ok([])
}

## Render the page for a target from fetched API responses.
export proc render(target: Str, responses: Map[ApiResponse], now_ms: Int) -> Result[Page, Error] {
  let parsed = routes.parse_target(target)?
  let path = parsed.path
  if path == "/" { return render_fleet.render_fleet(target, parsed.params, now_ms, responses) }
  if path.starts_with("/host/") {
    let host_id = path[6..]
    if !valid_host_id(host_id) { return not_found_page(target, now_ms) }
    return render_host.render_host(target, host_id, parsed.params, now_ms, responses)
  }
  if path == "/services" { return render_services.render_services(target, parsed.params, now_ms, responses) }
  if path.starts_with("/service/") {
    let name = path[9..]
    if !valid_service_name(name) { return not_found_page(target, now_ms) }
    return render_service.render_service(target, name, parsed.params, now_ms, responses)
  }
  not_found_page(target, now_ms)
}
