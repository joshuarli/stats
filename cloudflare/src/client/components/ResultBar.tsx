import { For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { count, percent } from "../format";
import type { ResultShare } from "../pages/project/application-events";
import "./results.css";

/** How work ended, as one proportional bar. With `onPick` every result is a button. */
export function ResultBar(props: { readonly shares: readonly ResultShare[]; readonly selected?: string | null | undefined; readonly onPick?: ((result: string) => void) | undefined }): JSX.Element {
  const total = () => props.shares.reduce((sum, share) => sum + share.count, 0);
  const label = (share: ResultShare) => `${share.result}: ${count(share.count)} (${percent(share.count / total() * 100)})`;
  const summary = () => props.shares.filter(share => share.count > 0).map(label).join(", ");
  return (
    <span class="result-bar" role={props.onPick === undefined ? "img" : "group"} aria-label={summary()}>
      <For each={props.shares.filter(share => share.count > 0)} keyed={share => share.result}>
        {share => (
          <Show when={props.onPick !== undefined} fallback={<i class={`result-${share().tone}`} style={`flex-grow:${share().count}`} title={label(share())} />}>
            <button type="button" class={`result-${share().tone}${props.selected && props.selected !== share().result ? " is-dim" : ""}`} style={`flex-grow:${share().count}`} title={label(share())} aria-label={label(share())}
              onClick={event => { event.stopPropagation(); props.onPick?.(share().result); }} />
          </Show>
        )}
      </For>
    </span>
  );
}
