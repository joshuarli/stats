# Dashboard fixtures

These fixtures were recorded once from the reference implementation at base commit
`c7a90118e800b49e734a2f8f01f8dd0faed04749`; the tests do not run Node.

- `frames/<capture>/<range>-host.stc1` and `-fleet.stc1` are STC1 frames encoded with
  the reference `cloudflare/test/support/history.ts` `encodeHistory` from the JSON
  captures in `packages/xsh-dashboard/captures/<capture>/` for `1h`, `24h` and `7d`. Host
  bundles contain `summary,disks,nets,filesystems,block`; fleet bundles contain the
  first four. The JSON captures carry no `volume` metadata, so neither do the frames.
  They are decoded by `history_decode.xsh` to prove the binary contract without Node.
- `services/*` are JSON responses recorded from the reference Node server built from
  `openNodeInstallation` and `createStatsServer` with the synthetic `web`/`batch`
  services and hosts used by `cloudflare/test/ui/services.spec.ts`, at frozen clock
  `2026-11-05T12:00:00Z`, for ranges `1h`, `6h` and `24h` where applicable. The open
  issue list and its occurrence page are served directly from the captured
  `packages/xsh-dashboard/captures/stats/observe-issues.json` and matching occurrence
  file; `services/issues-resolved.json` is the empty resolved page.
- `reference/format_cases.json` was recorded with Node 26.13.1 (`TZ=UTC`,
  `LANG=en_US.UTF-8`) from the reference `cloudflare/src/client/format.ts` and
  `health.ts`.
- `golden/*.html` is the expected HTML for the captured pages, rendered by the XSH
  pages from these responses and frozen clocks. Host pages also answer the optional
  `/api/v1/services` and `/api/v1/hosts/<id>/services` targets with an empty service list
  because the host captures do not include them.
