import { For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import type { Occurrence } from "../../../observe/core/store";
import { isInApp } from "../../../observe/core/stack";
import { Info } from "../../components/Info";

export function ErrorFrames(props: { readonly occurrence: Pick<Occurrence, "name" | "message" | "operation" | "frames" | "source"> }): JSX.Element {
  return (
    <div class="frames">
      <div class="frames-head">
        <b>{props.occurrence.name}</b>
        <Show when={props.occurrence.operation}>{operation => <span class="op-tag">{operation()}</span>}</Show>
        <span class="cell-note">{props.occurrence.source}</span>
      </div>
      <Show when={props.occurrence.source !== "application"} fallback={<p class="frames-message withheld">Error code reported by the application; application telemetry carries no message or stack.</p>}>
        <p class={props.occurrence.message === null ? "frames-message withheld" : "frames-message"}>{props.occurrence.message ?? <>Message withheld <Info title="Withheld message">Only listed error types keep their text.</Info></>}</p>
      </Show>
      <ol class="frames-list">
        <For each={props.occurrence.frames}>{frame => (
          <li class={isInApp(frame) ? "in-app" : undefined}>
            <span class="frame-fn">{frame.fn ?? "anonymous"}</span>
            <span class="frame-loc">{frame.file}:{frame.line}:{frame.column}</span>
          </li>
        )}</For>
      </ol>
    </div>
  );
}
