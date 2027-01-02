# XSH dashboard

Server-rendered Stats dashboard replacing the Solid client. Pages are HTML, CSS and
inline SVG built by XSH from API responses; the only browser script is the plain
JavaScript in `assets/app.js`.

## Shared interface

`pages.xsh` exports:

- `ApiResponse` and `Page` records with `status`, `media` and `body: Bytes`.
- `proc needs(target, now_ms) -> Result[List[Str], Error]` for the same-origin API GET
  targets a page starts with.
- `proc needs_after(target, responses, now_ms) -> Result[List[Str], Error]` for one
  further round of targets that depend on earlier responses.
- `proc render(target, responses, now_ms) -> Result[Page, Error]`.

Supported page targets are `/`, `/host/ID`, `/services` and `/service/NAME`. Query
parameters carry `range`, `from`/`to` zoom, `section`, `sort`/`dir`, pagination and
filter state. Unknown paths render a 404 page.

`assets/` holds the one stylesheet, one script, `llms.txt`, the favicon and any icons.
The page links `/assets/styles.css`, `/assets/app.js` and `/assets/favicon.svg`.

## Rendering rules

- All telemetry text passes through `html.escape` in `html.xsh`.
- No inline scripts, inline event handlers or inline style attributes are emitted, so
  the strict `default-src 'self'; style-src 'self'; script-src 'self'` policy in
  `cloudflare/src/core/http.ts` applies without exceptions. SVG geometry carries
  numbers in attributes rather than style declarations.
- Charts are downsampled on the server to at most 160 points and sparklines to at most
  80 points, preserving gaps. Every chart has an accessible summary label and a data
  table with the plotted values; crosshair values are read from that table.
- A failed read shows its error next to sections that still rendered.
- Times are rendered in UTC for deterministic server output. The old browser client
  rendered them in the browser's local time zone.

## Browser script

`assets/app.js` is at most 300 lines and has no build step. It refreshes page content
every 15 seconds while the tab is visible, live and unzoomed without losing scroll or
focus; moves a chart crosshair from the chart's data table; navigates to a zoom query
when a plot is dragged (respecting the server-provided minimum span); remembers the
light/dark theme; and posts issue resolve/reopen writes, showing failures in the
feedback region. Without the script every page still renders and all links work.

## Fixtures and tests

`fixtures/README.md` records how the STC1 history frames, recorded reference service
responses and formatting cases were produced. `fixtures/golden/` holds the expected
HTML for the hosts list, every captured host at 1h/24h/7d, the services list and all
five service sections.

```sh
xsht check packages/xsh-dashboard
xsht test packages/xsh-dashboard
```

`preview.xsh` writes a browsable directory tree with assets copied beside the pages and
the harness clocks frozen:

```sh
xsh packages/xsh-dashboard/preview.xsh .work/tmp/preview
```

After an intended change, look at the preview, then copy its pages over the files of the
same route in `fixtures/golden/`.
