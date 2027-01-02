(() => {
  "use strict";
  const STORE_THEME = "stats.theme";
  const STORE_LIVE = "stats.live";
  const REFRESH_MS = 15000;
  const PLOT_WIDTH = 1000;
  const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

  const read = (key) => { try { return window.localStorage.getItem(key); } catch { return null; } };
  const write = (key, value) => { try { window.localStorage.setItem(key, value); } catch { /* optional */ } };

  let live = read(STORE_LIVE) !== "off";
  let lastRefresh = Date.now();
  let loadedAt = lastRefresh;
  let refreshing = false;

  const applyTheme = (theme) => {
    const dark = theme === "dark";
    document.documentElement.classList.toggle("theme-dark", dark);
    write(STORE_THEME, dark ? "dark" : "light");
  };
  applyTheme(read(STORE_THEME) === "dark" ? "dark" : "light");
  const hasZoom = () => { const p = new URL(location.href).searchParams; return p.has("from") && p.has("to"); };

  const syncLiveButtons = () => {
    for (const button of document.querySelectorAll('[data-action="live"]')) {
      button.classList.toggle("on", live);
      button.setAttribute("aria-pressed", live ? "true" : "false");
    }
  };

  const selectorFor = (element) => {
    if (!(element instanceof Element) || element === document.body) return null;
    if (element.id) return `#${CSS.escape(element.id)}`;
    if (element.dataset.action) return `[data-action="${CSS.escape(element.dataset.action)}"]`;
    if (element.hasAttribute("data-issue-action")) {
      const fingerprint = element.getAttribute("data-fingerprint") ?? "";
      return `[data-issue-action][data-fingerprint="${CSS.escape(fingerprint)}"]`;
    }
    const parts = [];
    let node = element;
    while (node instanceof Element && node !== document.documentElement) {
      if (node.id) {
        parts.unshift(`#${CSS.escape(node.id)}`);
        break;
      }
      let index = 1;
      let sibling = node;
      while ((sibling = sibling.previousElementSibling) !== null) index += 1;
      parts.unshift(`:nth-child(${index})`);
      node = node.parentElement;
    }
    return parts.length ? parts.join(" > ") : null;
  };

  const refreshFailed = () => {
    const main = document.querySelector("main.content");
    if (main === null || main.querySelector("[data-refresh-failed]") !== null) return;
    const notice = document.createElement("p");
    notice.className = "notice notice-warn";
    notice.dataset.refreshFailed = "";
    notice.setAttribute("role", "status");
    notice.textContent = `Refresh failed. This data is from ${localText(loadedAt)}.`;
    main.prepend(notice);
  };

  // Reader state the server does not know: opened sections and sideways scroll.
  const readerState = (main) => [
    ...Array.from(main.querySelectorAll("details"), (element) => [selectorFor(element), "open", element.open]),
    ...Array.from(main.querySelectorAll(".table-scroll"), (element) => [selectorFor(element), "scrollLeft", element.scrollLeft]),
  ];

  const refresh = async () => {
    if (refreshing) return;
    refreshing = true;
    const active = document.activeElement, focusSelector = active instanceof HTMLElement ? selectorFor(active) : null;
    const x = window.scrollX, y = window.scrollY;
    try {
      const response = await fetch(location.href, { headers: { Accept: "text/html" }, cache: "no-store", credentials: "same-origin" });
      if (!response.ok) throw new Error(`refresh answered ${response.status}`);
      const text = await response.text();
      const parsed = new DOMParser().parseFromString(text, "text/html");
      const nextMain = parsed.querySelector("main.content");
      const main = document.querySelector("main.content");
      if (nextMain === null || main === null) throw new Error("refresh answered another page");
      main.querySelector("[data-refresh-failed]")?.remove();
      const state = readerState(main);
      document.title = parsed.title;
      main.replaceChildren(...Array.from(nextMain.childNodes));
      for (const [selector, property, value] of state) {
        const element = document.querySelector(selector);
        if (element !== null && property in element) element[property] = value;
      }
      loadedAt = Date.now();
      window.scrollTo(x, y);
      if (focusSelector !== null) {
        const restored = document.querySelector(focusSelector);
        if (restored instanceof HTMLElement && document.activeElement === document.body) restored.focus({ preventScroll: true });
      }
      initCharts();
    } catch {
      refreshFailed();
    } finally {
      lastRefresh = Date.now();
      refreshing = false;
    }
  };

  const pad = (value) => String(value).padStart(2, "0");
  // Matches the UTC text from format.xsh, in the reader's time zone.
  const localText = (ms, span) => {
    const at = new Date(ms);
    const day = `${MONTHS[at.getMonth()]} ${at.getDate()}`;
    const minute = `${pad(at.getHours())}:${pad(at.getMinutes())}`;
    const second = `${minute}:${pad(at.getSeconds())}`;
    if (span === undefined) return `${day}, ${second}`;
    return span <= 900000 ? second : span <= 129600000 ? minute : `${day} ${minute}`;
  };
  const localizeTimes = () => {
    for (const element of document.querySelectorAll("[data-ms]")) {
      element.textContent = localText(Number(element.dataset.ms), element.dataset.span === undefined ? undefined : Number(element.dataset.span));
    }
    for (const table of document.querySelectorAll("table[data-span]")) {
      for (const row of table.querySelectorAll("tr[data-at]")) {
        const heading = row.querySelector("th");
        if (heading !== null) heading.textContent = localText(Number(row.dataset.at), Number(table.dataset.span));
      }
    }
  };

  const initCharts = () => {
    localizeTimes();
    for (const chart of document.querySelectorAll(".chart[data-chart]")) {
      const plot = chart.querySelector("[data-chart-plot]");
      const svg = plot?.querySelector("svg");
      const table = chart.querySelector("table[data-chart-table]");
      const tip = chart.querySelector(".chart-tip");
      const crosshair = chart.querySelector(".chart-crosshair");
      const zoomRect = chart.querySelector(".chart-zoom");
      if (!(plot instanceof HTMLElement) || !(svg instanceof SVGElement) || !(table instanceof HTMLElement)) continue;
      const rows = Array.from(table.querySelectorAll("tbody tr")).map((row) => ({
        at: Number(row.getAttribute("data-at")), time: row.querySelector("th")?.textContent ?? "",
        cells: Array.from(row.querySelectorAll("td")).map((cell) => ({ value: cell.getAttribute("data-null") === "true" ? null : cell.textContent ?? "", empty: cell.getAttribute("data-null") === "true" })),
      }));
      if (rows.length === 0) continue;
      const labels = Array.from(table.querySelectorAll("thead th")).slice(1).map((cell) => cell.textContent ?? "");
      const colors = Array.from(chart.querySelectorAll(".legend-swatch")).map((swatch) => Array.from(swatch.classList).find((name) => name.startsWith("viz-")) ?? "");
      const from = Number(chart.getAttribute("data-from"));
      const to = Number(chart.getAttribute("data-to"));
      const minZoom = Number(chart.getAttribute("data-min-zoom"));
      const span = to > from ? to - from : 1;
      let selected = -1;
      let dragging = null;

      const plotTime = (clientX) => {
        const box = svg.getBoundingClientRect();
        const frac = Math.min(1, Math.max(0, (clientX - box.left) / Math.max(box.width, 1)));
        return { viewX: frac * PLOT_WIDTH, time: from + frac * span };
      };
      const showAt = (index, clientX) => {
        if (index < 0 || index >= rows.length) return;
        selected = index;
        const row = rows[index];
        const frac = (row.at - from) / span;
        const viewX = Math.min(1, Math.max(0, frac)) * PLOT_WIDTH;
        if (crosshair instanceof SVGElement) {
          crosshair.classList.add("active");
          crosshair.setAttribute("x1", String(viewX));
          crosshair.setAttribute("x2", String(viewX));
        }
        if (tip instanceof HTMLElement) {
          tip.replaceChildren();
          const heading = document.createElement("b");
          heading.textContent = row.time;
          tip.appendChild(heading);
          for (let i = 0; i < labels.length; i += 1) {
            const cell = row.cells[i];
            if (cell === undefined || cell.empty) continue;
            const line = document.createElement("div");
            const swatch = document.createElement("i");
            swatch.className = colors[i] ?? "";
            const name = document.createElement("span");
            name.textContent = labels[i];
            const amount = document.createElement("em");
            amount.textContent = cell.value;
            line.append(swatch, name, amount);
            tip.appendChild(line);
          }
          tip.hidden = false;
          tip.classList.toggle("left", clientX !== undefined && clientX < plot.getBoundingClientRect().left + plot.getBoundingClientRect().width * 0.55);
        }
      };
      const hide = () => {
        if (crosshair instanceof SVGElement) crosshair.classList.remove("active");
        if (tip instanceof HTMLElement) tip.hidden = true;
      };
      const nearest = (time) => {
        let best = 0, distance = Infinity;
        for (let i = 0; i < rows.length; i += 1) { const away = Math.abs(rows[i].at - time); if (away < distance) { distance = away; best = i; } }
        return best;
      };
      plot.addEventListener("pointermove", (event) => {
        if (dragging !== null) {
          const { viewX } = plotTime(event.clientX);
          const x1 = Math.min(dragging.viewX, viewX);
          const width = Math.abs(viewX - dragging.viewX);
          if (zoomRect instanceof SVGElement) {
            zoomRect.classList.add("active");
            zoomRect.setAttribute("x", String(x1));
            zoomRect.setAttribute("width", String(width));
          }
          return;
        }
        const point = plotTime(event.clientX);
        showAt(nearest(point.time), event.clientX);
      });
      plot.addEventListener("pointerleave", () => { if (dragging === null) hide(); });
      plot.addEventListener("pointerdown", (event) => {
        const point = plotTime(event.clientX);
        dragging = { viewX: point.viewX, x: event.clientX, time: point.time };
        if (plot.setPointerCapture) plot.setPointerCapture(event.pointerId);
      });
      plot.addEventListener("pointerup", (event) => {
        if (dragging === null) return;
        const start = dragging;
        dragging = null;
        if (zoomRect instanceof SVGElement) zoomRect.classList.remove("active");
        const point = plotTime(event.clientX);
        if (Math.abs(event.clientX - start.x) < 8) {
          showAt(nearest(start.time), event.clientX);
          return;
        }
        const fromMs = Math.round(Math.min(start.time, point.time));
        const toMs = Math.round(Math.max(start.time, point.time));
        if (toMs - fromMs < minZoom) { hide(); return; }
        const url = new URL(location.href);
        url.searchParams.set("from", String(fromMs));
        url.searchParams.set("to", String(toMs));
        location.href = url.toString();
      });
      plot.addEventListener("pointercancel", () => {
        dragging = null;
        if (zoomRect instanceof SVGElement) zoomRect.classList.remove("active");
      });
      plot.addEventListener("keydown", (event) => {
        if (!["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key)) return;
        event.preventDefault();
        const current = selected < 0 ? rows.length - 1 : selected;
        const next = event.key === "Home" ? 0 : event.key === "End" ? rows.length - 1 : Math.min(rows.length - 1, Math.max(0, current + (event.key === "ArrowLeft" ? -1 : 1)));
        showAt(next, undefined);
      });
      plot.addEventListener("focus", () => showAt(selected < 0 ? rows.length - 1 : selected, undefined));
      plot.addEventListener("blur", hide);
    }
  };

  document.addEventListener("click", async (event) => {
    const target = event.target instanceof Element ? event.target : null;
    if (target === null) return;
    const themeButton = target.closest('[data-action="theme"]');
    if (themeButton !== null) { applyTheme(document.documentElement.classList.contains("theme-dark") ? "light" : "dark"); return; }
    const liveButton = target.closest('[data-action="live"]');
    if (liveButton !== null) { live = !live; write(STORE_LIVE, live ? "on" : "off"); syncLiveButtons(); if (live && !hasZoom()) void refresh(); return; }
    const refreshButton = target.closest('[data-action="refresh"]');
    if (refreshButton !== null) { void refresh(); return; }
    const issueButton = target.closest("[data-issue-action]");
    if (issueButton === null) return;
    event.preventDefault();
    const service = issueButton.getAttribute("data-service") ?? "";
    const fingerprint = issueButton.getAttribute("data-fingerprint") ?? "";
    const nextState = issueButton.getAttribute("data-next-state") ?? "resolved";
    if (issueButton.disabled) return;
    issueButton.disabled = true;
    const feedback = document.querySelector("[data-issue-feedback]");
    const pending = nextState === "resolved" ? "Resolving issue…" : "Reopening issue…";
    const done = nextState === "resolved" ? "Issue resolved." : "Issue reopened.";
    if (feedback instanceof HTMLElement) {
      feedback.hidden = false;
      feedback.dataset.state = "pending";
      feedback.setAttribute("role", "status");
      feedback.textContent = pending;
    }
    try {
      const response = await fetch(`/api/observe/${encodeURIComponent(service)}/issues/${fingerprint}/state`, {
        method: "POST",
        credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ state: nextState }),
      });
      if (!response.ok) throw new Error(`Could not mark the issue ${nextState} (${response.status})`);
      if (feedback instanceof HTMLElement) {
        feedback.dataset.state = "succeeded";
        feedback.textContent = done;
      }
      await refresh();
      const nextFeedback = document.querySelector("[data-issue-feedback]");
      if (nextFeedback instanceof HTMLElement) {
        nextFeedback.hidden = false;
        nextFeedback.dataset.state = "succeeded";
        nextFeedback.setAttribute("role", "status");
        nextFeedback.textContent = done;
        nextFeedback.focus({ preventScroll: true });
      }
    } catch (error) {
      if (feedback instanceof HTMLElement) {
        feedback.hidden = false;
        feedback.dataset.state = "failed";
        feedback.setAttribute("role", "alert");
        feedback.textContent = error instanceof Error && error.message.length > 0 ? error.message : "Could not change the issue";
      }
    } finally {
      if (issueButton.isConnected) issueButton.disabled = false;
    }
  });

  syncLiveButtons();
  initCharts();
  window.setInterval(() => {
    if (document.visibilityState === "visible" && live && !hasZoom() && Date.now() - lastRefresh >= REFRESH_MS) void refresh();
  }, 1000);
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "visible" && live && !hasZoom() && Date.now() - lastRefresh >= REFRESH_MS) void refresh();
  });
})();
