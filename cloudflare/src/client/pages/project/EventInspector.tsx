import { createMemo, For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { bytes, count, dateTime, elapsed } from "../../format";
import type { AppEvent } from "./application-events";
import type { EventFilter } from "./event-filter";
import { operationLabel } from "./native-overview";

const NAMES: Readonly<Record<string, string>> = { read_bytes: "Read", written_bytes: "Written", waited_ms: "Queued" };
const SHOWN_ELSEWHERE: ReadonlySet<string> = new Set(["requested_bytes", "http_status", "exit_code"]);
const MIN_COMPARED = 10;

function amount(key: string, value: number): string {
  if (key.endsWith("_bytes")) return bytes(value);
  if (key.endsWith("_kib")) return bytes(value * 1024);
  if (key.endsWith("_ms")) return elapsed(value);
  if (key.endsWith("_us")) return elapsed(value / 1000);
  return value.toLocaleString();
}

/** One event in full, with the ways to reach the events around it and like it. */
export function EventInspector(props: {
  readonly event: AppEvent;
  readonly all: readonly AppEvent[];
  readonly position: number;
  readonly of: number;
  readonly filter: EventFilter;
  readonly onStep: (by: number) => void;
  readonly onResult: (result: string) => void;
  readonly onOperation: (operation: string) => void;
  readonly onZoom: () => void;
}): JSX.Element {
  const same = createMemo(() => props.all.filter(event => event.operation === props.event.operation));
  const slowerThan = () => Math.round(same().filter(event => event.ms < props.event.ms).length / same().length * 100);
  const alike = createMemo(() => props.all.filter(event => event.result === props.event.result).length);
  const memory = () => {
    const { peak_bytes: used, granted_bytes: granted } = props.event.work;
    return used === undefined || granted === undefined || granted === 0 ? undefined : { used, granted, share: used / granted };
  };
  const facts = () => Object.entries(props.event.work).filter(([key]) => !SHOWN_ELSEWHERE.has(key) && (memory() === undefined || (key !== "peak_bytes" && key !== "granted_bytes")));
  return <>
    <div class="event-inspect-head">
      <b><i class={`result-swatch result-${props.event.tone}`} />{props.event.result}</b>
      <span class="event-steps">
        <button type="button" class="event-step" aria-label="Earlier event" disabled={props.position <= 0} onClick={() => props.onStep(-1)}>‹</button>
        <span class="cell-note">{count(props.position + 1)} of {count(props.of)}</span>
        <button type="button" class="event-step" aria-label="Later event" disabled={props.position >= props.of - 1} onClick={() => props.onStep(1)}>›</button>
      </span>
    </div>
    <span class="cell-note">{operationLabel(props.event.operation)}, {dateTime(props.event.atMs)}</span>
    <Show when={props.event.message}>{message => <p class="event-message">{message()}</p>}</Show>
    <Show when={memory()}>{value => (
      <div class="capacity">
        <div class="capacity-track"><span class={`capacity-fill tone-${value().share >= 0.95 ? "bad" : value().share >= 0.85 ? "warn" : "ok"}`} style={`width:${Math.min(100, value().share * 100)}%`} /></div>
        <div class="capacity-label"><strong>{bytes(value().used)}</strong><span>of {bytes(value().granted)} memory</span></div>
      </div>
    )}</Show>
    <dl class="event-facts">
      <div><dt>Took</dt><dd>{elapsed(props.event.ms)}</dd></div>
      <Show when={same().length >= MIN_COMPARED}><div><dt>Slower than</dt><dd>{slowerThan()}% of these</dd></div></Show>
      <For each={facts()}>{([key, value]) => <div><dt>{NAMES[key] ?? key.replaceAll("_", " ")}</dt><dd>{amount(key, value)}</dd></div>}</For>
      <div><dt>Release</dt><dd class="event-release" title={props.event.release}>{props.event.release}</dd></div>
    </dl>
    <div class="event-actions">
      <Show when={props.filter.result === null}><button type="button" class="link" onClick={() => props.onResult(props.event.result)}>All {count(alike())} with {props.event.result}</button></Show>
      <Show when={props.filter.operation === null}><button type="button" class="link" onClick={() => props.onOperation(props.event.operation)}>All {count(same().length)} of {operationLabel(props.event.operation)}</button></Show>
      <button type="button" class="link" onClick={() => props.onZoom()}>Zoom page to this event</button>
    </div>
  </>;
}
