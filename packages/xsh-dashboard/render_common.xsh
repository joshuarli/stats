##! Shared document shell, time bar, widgets, icons and escaping helpers.
use format
use html
use metrics
use model
use os_marks
use routes

## Inline SVG icon markup.
export pure icon(name: Str, size: Int) -> Str {
  let body = match name {
    "info" => "<circle cx=\"8\" cy=\"8\" r=\"6.4\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\"></circle><line x1=\"8\" y1=\"7\" x2=\"8\" y2=\"11\" stroke=\"currentColor\" stroke-width=\"1.4\"></line><circle cx=\"8\" cy=\"4.8\" r=\"0.9\" fill=\"currentColor\"></circle>"
    "refresh" => "<path d=\"M13 8a5 5 0 1 1-1.6-3.7M13 2.5V6h-3.5\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\"></path>"
    "chevronLeft" => "<path d=\"M10 3L5 8l5 5\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.5\" stroke-linecap=\"round\" stroke-linejoin=\"round\"></path>"
    "chevronRight" => "<path d=\"M6 3l5 5-5 5\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.5\" stroke-linecap=\"round\" stroke-linejoin=\"round\"></path>"
    "arrowRight" => "<path d=\"M2 8h11M9 4l4 4-4 4\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\"></path>"
    "search" => "<circle cx=\"7\" cy=\"7\" r=\"4.5\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\"></circle><line x1=\"10.5\" y1=\"10.5\" x2=\"14\" y2=\"14\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\"></line>"
    "host" => "<rect x=\"2\" y=\"3\" width=\"12\" height=\"8\" rx=\"1.5\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.3\"></rect><line x1=\"5\" y1=\"13.5\" x2=\"11\" y2=\"13.5\" stroke=\"currentColor\" stroke-width=\"1.3\"></line><line x1=\"8\" y1=\"11\" x2=\"8\" y2=\"13.5\" stroke=\"currentColor\" stroke-width=\"1.3\"></line>"
    "disk" => "<ellipse cx=\"8\" cy=\"4\" rx=\"5\" ry=\"2\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.3\"></ellipse><path d=\"M3 4v8c0 1.1 2.2 2 5 2s5-.9 5-2V4\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.3\"></path>"
    "network" => "<circle cx=\"8\" cy=\"8\" r=\"6.2\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.3\"></circle><path d=\"M2 8h12M8 1.8c2 2 2 10.4 0 12.4M8 1.8c-2 2-2 10.4 0 12.4\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.2\"></path>"
    "activity" => "<path d=\"M1.5 8h3l2-5 3 10 2-5h3\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.4\" stroke-linecap=\"round\" stroke-linejoin=\"round\"></path>"
    else => "<circle cx=\"8\" cy=\"8\" r=\"3\" fill=\"currentColor\"></circle>"
  }
  f"<svg class=\"icon\" width=\"{size}\" height=\"{size}\" viewBox=\"0 0 16 16\" aria-hidden=\"true\">{body}</svg>"
}

## Operating system logo, or the host fallback icon.
export pure os_logo(os: Str?, size: Int, tile: Bool, labelled: Bool) -> Str {
  guard let family = os_marks.family(os) else { return "" }
  let path = os_marks.PATHS.get(family) ?? ""
  let color = os_marks.COLORS.get(family) ?? "#000000"
  let wrapper_class = if tile { "os-logo os-logo-tile" } else { "os-logo" }
  let label = if labelled { f" role=\"img\" aria-label=\"{html.escape(os ?? "operating system")} logo\"" } else { " aria-hidden=\"true\"" }
  let title = if os != null { f" title=\"{html.escape(os ?? "")}\"" } else { "" }
  f"<span class=\"{wrapper_class}\"{title}{label}><svg width=\"{size}\" height=\"{size}\" viewBox=\"0 0 24 24\" fill=\"{html.escape(color)}\" aria-hidden=\"true\"><path d=\"{html.escape(path)}\"></path></svg></span>"
}

## Coloured status dot.
export pure status_dot(tone: Str, label: Str?) -> Str {
  let accessible = if label != null { f" role=\"img\" aria-label=\"{html.escape(label ?? "")}\"" } else { " aria-hidden=\"true\"" }
  f"<span class=\"status-dot tone-{html.escape(tone)}\"{accessible}></span>"
}

## Health glyph and label mark.
export pure health_mark(health: Str?, show_ok: Bool, labelled: Bool) -> Str {
  guard let state = health else { return "" }
  if state == "ok" and !show_ok { return "" }
  let glyph = format.health_glyph(state)
  let label = format.health_label(state)
  let text_class = if labelled and state != "ok" { "health-text" } else { "sr-only" }
  f"<span class=\"health health-{html.escape(state)}\"><span class=\"health-icon\" aria-hidden=\"true\">{html.escape(glyph)}</span><span class=\"{text_class}\">{html.escape(label)}</span></span>"
}

## Pill badge.
export pure badge(tone: Str, text: Str, dot: Bool) -> Str {
  let dot_html = if dot { f"<span class=\"badge-dot\" aria-hidden=\"true\"></span>" } else { "" }
  f"<span class=\"badge badge-{html.escape(tone)}\">{dot_html}{html.escape(text)}</span>"
}

## Status badge for a host label.
export pure host_badge(label: Str) -> Str {
  badge(format.host_status_tone(label), label, true)
}

## Page title header with optional mark and extra badges.
export pure page_header(title: Str, mark: Str, extra: Str, subtitle: Str) -> Str {
  let sub = if subtitle == "" { "" } else { f"<span class=\"page-sub\">{html.escape(subtitle)}</span>" }
  f"<header class=\"page-header\"><div class=\"page-title\">{mark}<h1>{html.escape(title)}</h1></div><div class=\"page-extra\">{extra}</div>{sub}</header>"
}

## Panel widget without client-side collapsing.
export pure widget(id: Str, title: Str, meta: Str, body_class: Str, body: Str) -> Str {
  let id_attr = if id == "" { "" } else { f" id=\"{html.escape(id)}\"" }
  let meta_html = if meta == "" { "" } else { f"<div class=\"widget-meta\">{meta}</div>" }
  f"<section class=\"widget\"{id_attr}><div class=\"widget-head\"><h2>{html.escape(title)}</h2>{meta_html}</div><div class=\"widget-body {html.escape(body_class)}\">{body}</div></section>"
}

## Informational or warning notice with escaped text.
export pure notice(tone: Str, text: Str) -> Str {
  f"<div class=\"notice notice-{html.escape(tone)}\" role=\"status\">{html.escape(text)}</div>"
}

## Error state with a title and detail.
export pure error_state(title: Str, detail: Str) -> Str {
  f"<div class=\"error-state\" role=\"alert\"><div class=\"error-icon\">{icon("info", 16)}</div><div class=\"error-content\"><p class=\"error-title\">{html.escape(title)}</p><p class=\"error-detail\">{html.escape(detail)}</p></div></div>"
}

## Empty state with optional action markup.
export pure empty_state(title: Str, detail: Str, action: Str) -> Str {
  let action_html = if action == "" { "" } else { f"<div class=\"empty-action\">{action}</div>" }
  f"<div class=\"empty-state\"><h3>{html.escape(title)}</h3><p>{html.escape(detail)}</p>{action_html}</div>"
}

## Split a formatted value into number and unit spans.
export pure metric_value_html(text: Str) -> Str {
  let matches = rx"[^0-9.,-]".find(text)
  if matches.is_empty() { return html.escape(text) }
  let split = matches[0].start
  if split <= 0 { return html.escape(text) }
  let number = text[..split]
  let unit = text[split..]
  f"{html.escape(number)}<span class=\"tile-unit\">{html.escape(unit)}</span>"
}

## Time range and window navigation bar.
export pure timebar(path: Str, params: List[routes.QueryParam], now_ms: Int, zoom: metrics.Zoom?) -> Str {
  let current_range = routes.range_of(params)
  var range_links: List[Str] = []
  for option in format.RANGES {
    let href = routes.build_url(path, routes.with_range(params, option))
    let pressed = if option == current_range and zoom == null { "true" } else { "false" }
    range_links += [f"<a class=\"segment\" href=\"{html.escape(href)}\" aria-pressed=\"{pressed}\">{html.escape(option)}</a>"]
  }
  var pan: List[Str] = []
  if let window = zoom {
    let back = routes.pan_zoom(window, -1, current_range, now_ms)
    let forward = routes.pan_zoom(window, 1, current_range, now_ms)
    pan += [f"<a class=\"icon-button\" href=\"{html.escape(routes.build_url(path, routes.with_zoom(params, back)))}\" aria-label=\"Pan back\">{icon("chevronLeft", 13)}</a>"]
    pan += [f"<a class=\"icon-button\" href=\"{html.escape(routes.build_url(path, routes.with_zoom(params, forward)))}\" aria-label=\"Pan forward\">{icon("chevronRight", 13)}</a>"]
  } else {
    pan += [f"<span class=\"icon-button is-disabled\" aria-hidden=\"true\">{icon("chevronLeft", 13)}</span>"]
    pan += [f"<span class=\"icon-button is-disabled\" aria-hidden=\"true\">{icon("chevronRight", 13)}</span>"]
  }
  let window_html = if let window = zoom {
    f"{time_html(window.fromMs)}{icon("arrowRight", 12)}{time_html(window.toMs)}<em>{html.escape(format.duration_short(window.toMs - window.fromMs))}</em>"
  } else {
    html.escape(format.RANGE_LABELS.get(current_range) ?? current_range)
  }
  let window_class = if zoom == null { "window" } else { "window zoomed" }
  let zoom_actions = if zoom != null {
    f"<a class=\"btn\" href=\"{html.escape(routes.build_url(path, routes.with_zoom(params, null)))}\">Reset</a>"
  } else { "" }
  let live = if zoom != null {
    f"<a class=\"btn live\" href=\"{html.escape(routes.build_url(path, routes.with_zoom(params, null)))}\"><span class=\"live-dot\" aria-hidden=\"true\"></span>Back to live</a>"
  } else {
    "<button class=\"btn live on\" type=\"button\" data-action=\"live\" aria-pressed=\"true\"><span class=\"live-dot\" aria-hidden=\"true\"></span>Live</button>"
  }
  let refresh = f"<button class=\"icon-button\" type=\"button\" data-action=\"refresh\" aria-label=\"Refresh\">{icon("refresh", 14)}</button>"
  let range_group = f"<div class=\"segmented\" role=\"group\" aria-label=\"Time range\">{range_links.join("")}</div>"
  let pan_group = f"<div class=\"pan\">{pan.join("")}</div>"
  let output = f"<output class=\"{window_class}\" aria-label=\"Visible time window\">{window_html}</output>"
  f"<div class=\"timebar\">{range_group}{pan_group}{output}{zoom_actions}{live}{refresh}<button class=\"btn theme-toggle\" type=\"button\" data-action=\"theme\" aria-label=\"Toggle color theme\">Theme</button></div>"
}

## Complete HTML document with the shared shell.
export pure page_shell(title: Str, active: Str, target: Str, content: List[Str], now_ms: Int) -> Str {
  let parsed = routes.parse_target(target) ?? routes.Target(path: "/", params: [])
  let params = parsed.params
  let path = parsed.path
  let zoom = routes.zoom_of(params)
  let current_range = routes.range_of(params)
  let hosts_active = if active == "hosts" { " page" } else { "false" }
  let services_active = if active == "services" { " page" } else { "false" }
  let hosts_href = routes.build_url("/", routes.with_range([], current_range))
  let services_href = routes.build_url("/services", routes.with_range([], current_range))
  let nav = f"<nav class=\"primary-nav\" aria-label=\"Primary\"><a href=\"{html.escape(hosts_href)}\" aria-current=\"{hosts_active}\">Hosts</a><a href=\"{html.escape(services_href)}\" aria-current=\"{services_active}\">Services</a></nav>"
  var out: List[Str] = []
  out += ["<!doctype html>"]
  out += ["<html lang=\"en\">"]
  out += ["<head>"]
  out += ["<meta charset=\"utf-8\">"]
  out += ["<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"]
  out += [f"<title>{html.escape(title)} · Stats</title>"]
  out += ["<link rel=\"stylesheet\" href=\"/assets/styles.css\">"]
  out += ["<link rel=\"icon\" href=\"/assets/favicon.svg\" type=\"image/svg+xml\">"]
  out += ["<script src=\"/assets/app.js\" defer></script>"]
  out += ["</head>"]
  out += ["<body>"]
  out += [f"<header class=\"topbar\"><div class=\"topbar-start\">{nav}</div>{timebar(path, params, now_ms, zoom)}</header>"]
  out += [f"<main class=\"content\" id=\"main\" data-target=\"{html.escape(target)}\">"]
  for line in content { out += [line] }
  out += ["</main>"]
  out += ["</body>"]
  out += ["</html>"]
  out.join("\n") + "\n"
}

## A moment that the browser rewrites in the reader's time zone.
export pure time_html(ms: Int) -> Str {
  f"<time data-ms=\"{ms}\">{html.escape(format.date_time(ms))}</time>"
}

## One headline summary cell.
export type SummaryCell = {label: Str, value: Str, detail: Str, health: Str?, trend: Str, href: Str?}

## Render a summary strip of headline cells.
export pure summary_strip(label: Str, cells: List[SummaryCell]) -> Str {
  var parts: List[Str] = []
  for cell in cells {
    let classes = if cell.health == "elevated" or cell.health == "critical" { "strip-cell is-" + (cell.health ?? "") } else { "strip-cell" }
    let mark = health_mark(cell.health, true, true)
    let trend_html = if cell.trend == "" { "" } else { f"<span class=\"tile-spark\">{cell.trend}</span>" }
    let body = f"<span class=\"tile-label\"><span>{html.escape(cell.label)}</span>{mark}</span><span class=\"tile-value\">{metric_value_html(cell.value)}</span><span class=\"tile-detail\">{html.escape(cell.detail)}</span>{trend_html}"
    if let href = cell.href {
      parts += [f"<a class=\"{classes} strip-link\" href=\"{html.escape(href)}\">{body}</a>"]
    } else {
      parts += [f"<div class=\"{classes} strip-still\">{body}</div>"]
    }
  }
  f"<section class=\"status-strip dense cols-{cells.len()}\" aria-label=\"{html.escape(label)}\">{parts.join("")}</section>"
}

## Render an HTML page response.
export pure html_page(status: Int, body: Str) -> model.Page {
  model.Page(status:, media: "text/html; charset=utf-8", body: bytes.from_text(body) ?? b"")
}
