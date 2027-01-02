##! HTML, attribute and SVG escaping for all dynamic text.
## Telemetry values pass through this one helper before entering markup.
export pure escape(text: Str) -> Str {
  if !rx"""[&<>"']""".matches(text) { return text }
  var out = text.replace("&", with: "&amp;")
  out = out.replace("<", with: "&lt;")
  out = out.replace(">", with: "&gt;")
  out = out.replace("\"", with: "&quot;")
  out = out.replace("'", with: "&#39;")
  return out
}
