import { createEffect, createMemo, createSignal, For, onSettled, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import type { TimeWindow } from "../../chart-data";
import { axisTime, count, elapsed } from "../../format";
import { RESULT_TONES, type AppEvent, type ResultTone } from "./application-events";

const BARS_HEIGHT = 64;
const DOTS_TOP = 84;
const HEIGHT = 336;
const BUCKETS = 72;
const REACH_PX = 14;
const DRAG_PX = 6;
const GRID_MS = [1, 10, 100, 1000, 10_000, 60_000, 600_000, 3_600_000];
const COLORS: Readonly<Record<ResultTone, string>> = { blue: "--viz-blue", aqua: "--viz-aqua", violet: "--viz-violet", serious: "--serious", critical: "--critical", ghost: "--viz-ghost" };

type Bucket = ReadonlyMap<ResultTone, number>;
const bucketSize = (bucket: Bucket) => [...bucket.values()].reduce((sum, value) => sum + value, 0);

/** Counts over time above, one dot per event by duration below. Dragging or choosing a bar narrows the time, a dot picks its event. */
export function EventPlot(props: {
  readonly events: readonly AppEvent[];
  readonly window: TimeWindow;
  readonly brush: TimeWindow | null;
  readonly selected: string | undefined;
  readonly onHover: (id: string | null) => void;
  readonly onPick: (id: string) => void;
  readonly onBrush: (brush: TimeWindow) => void;
  readonly onStep: (by: number) => void;
  readonly onDraw: () => void;
}): JSX.Element {
  let canvas!: HTMLCanvasElement;
  const [width, setWidth] = createSignal(0);
  const [drag, setDrag] = createSignal<{ readonly from: number; readonly to: number } | null>(null);
  const [tip, setTip] = createSignal<{ readonly x: number; readonly text: string } | null>(null);
  onSettled(() => {
    const observer = new ResizeObserver(() => setWidth(canvas.clientWidth));
    observer.observe(canvas);
    return () => observer.disconnect();
  });

  const span = () => props.window.toMs - props.window.fromMs;
  const x = (atMs: number) => (atMs - props.window.fromMs) / span() * width();
  const timeAt = (left: number) => props.window.fromMs + Math.min(1, Math.max(0, left / width())) * span();
  const bucketAt = (left: number) => Math.min(BUCKETS - 1, Math.max(0, Math.floor(left / width() * BUCKETS)));
  const bucketStart = (index: number) => props.window.fromMs + index / BUCKETS * span();
  const top = createMemo(() => Math.log10(props.events.reduce((most, event) => Math.max(most, event.ms), 1000)) + 0.12);
  const bottom = createMemo(() => Math.log10(props.events.reduce((least, event) => event.ms > 0 ? Math.min(least, event.ms) : least, 1000)) - 0.35);
  const y = (ms: number) => DOTS_TOP + (1 - Math.max(0, Math.log10(Math.max(ms, 0.001)) - bottom()) / (top() - bottom())) * (HEIGHT - DOTS_TOP - 8);
  const grid = () => GRID_MS.filter(ms => Math.log10(ms) < top() && Math.log10(ms) > bottom());
  const buckets = createMemo((): readonly Bucket[] => {
    const found = Array.from({ length: BUCKETS }, () => new Map<ResultTone, number>());
    for (const event of props.events) {
      const bucket = found[Math.min(BUCKETS - 1, Math.max(0, Math.floor((event.atMs - props.window.fromMs) / span() * BUCKETS)))]!;
      bucket.set(event.tone, (bucket.get(event.tone) ?? 0) + 1);
    }
    return found;
  });
  const points = createMemo(() => props.events.map(event => ({ left: x(event.atMs), down: y(event.ms), event })));

  createEffect(() => ({ width: width(), selected: props.selected, buckets: buckets(), points: points() }), state => {
    const context = canvas.getContext("2d");
    if (context === null || state.width === 0) return;
    const ratio = window.devicePixelRatio;
    canvas.width = state.width * ratio;
    canvas.height = HEIGHT * ratio;
    context.scale(ratio, ratio);
    const style = getComputedStyle(canvas);
    const paint = (tone: ResultTone, quiet: number, loud: number) => {
      context.fillStyle = style.getPropertyValue(COLORS[tone]).trim();
      context.globalAlpha = tone === "blue" ? quiet : loud;
    };
    const most = Math.max(1, ...state.buckets.map(bucketSize));
    const slot = state.width / BUCKETS;
    for (const [index, bucket] of state.buckets.entries()) {
      let base = BARS_HEIGHT;
      for (const tone of RESULT_TONES) {
        const events = bucket.get(tone);
        if (events === undefined) continue;
        const tall = Math.max(1, events / most * (BARS_HEIGHT - 4));
        paint(tone, 0.55, 0.9);
        context.fillRect(index * slot + 0.5, base - tall, Math.max(1, slot - 1.5), tall);
        base -= tall;
      }
    }
    const radius = state.points.length > 1500 ? 2.25 : state.points.length > 300 ? 3 : 4;
    const circle = (left: number, down: number, size: number) => { context.beginPath(); context.arc(left, down, size, 0, Math.PI * 2); };
    for (const tone of RESULT_TONES) {
      paint(tone, 0.4, 0.8);
      for (const { left, down, event } of state.points) if (event.tone === tone) { circle(left, down, radius); context.fill(); }
    }
    context.globalAlpha = 1;
    const chosen = state.points.find(({ event }) => event.id === state.selected);
    if (chosen !== undefined) {
      context.strokeStyle = style.getPropertyValue("--text").trim();
      context.lineWidth = 1.5;
      circle(chosen.left, chosen.down, radius + 3.5);
      context.stroke();
    }
    props.onDraw();
  });

  const nearest = (left: number, down: number): AppEvent | undefined => {
    let best: AppEvent | undefined;
    let distance = REACH_PX ** 2;
    for (const point of points()) {
      const away = (point.left - left) ** 2 + (point.down - down) ** 2;
      if (away < distance) { best = point.event; distance = away; }
    }
    return best;
  };
  const place = (event: PointerEvent) => { const box = canvas.getBoundingClientRect(); return { left: event.clientX - box.left, down: event.clientY - box.top }; };
  const press = (event: PointerEvent) => {
    canvas.setPointerCapture(event.pointerId);
    const { left } = place(event);
    setDrag({ from: left, to: left });
  };
  const move = (event: PointerEvent) => {
    const { left, down } = place(event);
    const start = drag();
    if (start !== null) { setDrag({ from: start.from, to: left }); return; }
    if (down > BARS_HEIGHT) { setTip(null); props.onHover(nearest(left, down)?.id ?? null); return; }
    const index = bucketAt(left);
    props.onHover(null);
    setTip({ x: (index + 0.5) / BUCKETS * width(), text: `${axisTime(bucketStart(index), span())}: ${count(bucketSize(buckets()[index]!))}` });
  };
  const release = (event: PointerEvent) => {
    const start = drag();
    setDrag(null);
    if (start === null) return;
    const { left, down } = place(event);
    if (Math.abs(left - start.from) > DRAG_PX) props.onBrush({ fromMs: timeAt(Math.min(left, start.from)), toMs: timeAt(Math.max(left, start.from)) });
    else if (down <= BARS_HEIGHT) props.onBrush({ fromMs: bucketStart(bucketAt(left)), toMs: bucketStart(bucketAt(left) + 1) });
    else { const found = nearest(left, down); if (found !== undefined) props.onPick(found.id); }
  };
  const leave = () => { props.onHover(null); setTip(null); };
  const step = (event: KeyboardEvent) => {
    if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
    event.preventDefault();
    event.stopPropagation();
    props.onStep(event.key === "ArrowLeft" ? -1 : 1);
  };
  const veil = () => {
    const moving = drag();
    if (moving !== null) return { left: Math.min(moving.from, moving.to), right: Math.max(moving.from, moving.to) };
    return props.brush === null ? null : { left: x(props.brush.fromMs), right: x(props.brush.toMs) };
  };

  return (
    <div class="event-plot">
      <div class="event-plot-area" style={`height:${HEIGHT}px`}>
        <For each={grid()}>{ms => <span class="event-grid" style={`top:${y(ms)}px`}><span>{elapsed(ms).replace(/m 0s$/u, " min").replace(".0", "")}</span></span>}</For>
        <canvas ref={element => { canvas = element; }} tabindex="0" role="slider" aria-label="Events by time and duration. Arrow keys step through them." aria-valuemin={props.events.length === 0 ? 0 : 1} aria-valuemax={props.events.length} aria-valuenow={props.events.findIndex(event => event.id === props.selected) + 1}
          onPointerDown={press} onPointerMove={move} onPointerUp={release} onPointerCancel={() => setDrag(null)} onPointerLeave={leave} onKeyDown={step} />
        <Show when={veil()}>{range => <span class="event-veil" style={`left:${range().left}px;width:${Math.max(1, range().right - range().left)}px`} />}</Show>
        <Show when={tip()}>{shown => <span class="event-tip" style={`left:${shown().x}px`}>{shown().text}</span>}</Show>
      </div>
      <div class="event-axis" aria-hidden="true"><For each={[0, 0.25, 0.5, 0.75, 1]}>{share => <span>{axisTime(props.window.fromMs + share * span(), span())}</span>}</For></div>
    </div>
  );
}
