import { createEffect, createMemo, createSignal, For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import { age, count } from "../../format";
import { useTelemetry } from "../../state";
import { createPagedList, Segmented, ShowMore, Widget } from "../../components/ui";
import { compareSortValues, createSort, SortHeader } from "../../components/sort";
import { decodeIssue, decodeOccurrences } from "../../../observe/client/decode";
import { Modal, Skeleton } from "@laputa-systems/ui-dashboard";
import { ActionStatus } from "@laputa-systems/ui-dashboard/feedback";
import "@laputa-systems/ui-dashboard/styles/feedback.css";
import { Term } from "../../components/Info";
import type { IssueSummary, Occurrence, Page } from "../../../observe/core/store";
import { ErrorFrames } from "./ErrorFrames";
import { keyedError, keyedValue, message, MOMENT, versionName, type KeyedResult, type Observability } from "./Observe";

const ISSUE_PAGE = 12;
const OCCURRENCE_PAGE = 10;

function IssueDetail(props: { readonly issue: IssueSummary; readonly occurrences: Page<Occurrence> | null; readonly occurrencesError: string | null; readonly observe: Observability; readonly focusFeedback: () => void }): JSX.Element {
  const { now } = useTelemetry();
  const o = props.observe;
  const issue = () => props.issue;
  const representative = () => props.occurrences?.items[0] ?? null;
  const { sort, sortBy } = createSort<"none" | "when" | "version" | "source">({ key: "none", direction: 1 });
  const occurrenceItems = createMemo(() => {
    const items = props.occurrences?.items ?? [];
    const key = sort().key;
    if (key === "none") return items;
    const direction = sort().direction;
    return [...items].sort((left, right) => {
      const leftValue = key === "when" ? left.atMs : key === "version" ? (left.version ?? "") : left.source;
      const rightValue = key === "when" ? right.atMs : key === "version" ? (right.version ?? "") : right.source;
      return compareSortValues(leftValue, rightValue) * direction || left.atMs - right.atMs;
    });
  });
  const occurrences = createPagedList(occurrenceItems, OCCURRENCE_PAGE);
  return (
    <>
      <div class="issue-head">
        <div class="issue-title">
          <b>{issue().name}</b>
          <Show when={issue().operation}>{operation => <span class="op-tag">{operation()}</span>}</Show>
        </div>
        <button class="btn btn-small" type="button" disabled={o.resolving()} onClick={event => { const button = event.currentTarget; const focused = document.activeElement === button; void o.changeState(issue().fingerprint, issue().state === "open" ? "resolved" : "open"); if (focused) queueMicrotask(() => { if (document.activeElement === button || document.activeElement === document.body) props.focusFeedback(); }); }}>
          {issue().state === "open" ? "Resolve" : "Reopen"}
        </button>
      </div>
      <dl class="issue-facts">
        <div><dt>Occurrences</dt><dd>{count(issue().occurrences)}</dd></div>
        <div><dt><Term hint="The earliest retained occurrence. Retention is 7 days, so this is not proof the issue never happened earlier.">First seen</Term></dt><dd>{age(issue().firstAtMs, now())}</dd></div>
        <div><dt>Last seen</dt><dd>{age(issue().lastAtMs, now())}</dd></div>
        <div><dt><Term hint="The version of the earliest retained occurrence. Unknown when that occurrence recorded no version.">Introduced in</Term></dt><dd title={issue().firstVersion ?? undefined}>{issue().firstVersion === null ? "unknown" : versionName(issue().firstVersion!)}<span class="issue-fact-note">{count(issue().versions)} {issue().versions === 1 ? "version" : "versions"}</span></dd></div>
      </dl>
      <Show when={props.occurrencesError}>{text => <div class="notice notice-warn" role="status"><span>{text()}</span></div>}</Show>
      <Show when={representative()} fallback={props.occurrencesError === null ? <Skeleton rows={4} /> : null}>{occurrence => <ErrorFrames occurrence={occurrence()} />}</Show>
      <h3 class="observe-subhead">Occurrences</h3>
      <div class="table-scroll" role="region" aria-label="Occurrences">
        <table class="data-table compact occurrence-table">
          <thead><tr>
            <SortHeader label="When" sortKey="when" sort={sort()} onSort={sortBy} />
            <SortHeader label="Version" sortKey="version" sort={sort()} onSort={sortBy} />
            <SortHeader label="Source" sortKey="source" sort={sort()} onSort={sortBy} />
          </tr></thead>
          <tbody>
            <For each={occurrences.visible()}>{occurrence => (
              <tr>
                <td title={MOMENT.format(occurrence.atMs)}>{age(occurrence.atMs, now())}</td>
                <td class="mono cell-note">{occurrence.version?.slice(0, 8) ?? "unknown"}</td>
                <td class="cell-note">{occurrence.source}</td>
              </tr>
            )}</For>
          </tbody>
        </table>
      </div>
      <ShowMore hidden={occurrences.hidden()} noun="occurrences" onMore={occurrences.more} />
    </>
  );
}

export function IssuesWidget(props: { readonly observe: Observability }): JSX.Element {
  const { now } = useTelemetry();
  const o = props.observe;
  let actionFeedback: HTMLDivElement | undefined;
  const items = () => o.issues()?.items ?? [];
  const paged = createPagedList(items, ISSUE_PAGE);
  createEffect(() => items().findIndex(issue => issue.fingerprint === o.issueId()), index => { if (index >= 0) paged.reveal(index); });
  const current = createMemo(() => items().find(issue => issue.fingerprint === o.issueId()) ?? null);
  const introducedVersions = createMemo(() => {
    const versions = new Map<string, string>();
    const selected = o.introducedIn();
    if (selected !== null) versions.set(selected, versionName(selected));
    for (const issue of items()) if (issue.firstVersion !== null) versions.set(issue.firstVersion, versionName(issue.firstVersion));
    return [...versions];
  });
  const moveSelection = (event: KeyboardEvent & { currentTarget: HTMLDivElement }) => {
    const index = items().findIndex(issue => issue.fingerprint === o.issueId());
    const target = event.key === "ArrowDown" ? index + 1 : event.key === "ArrowUp" ? index - 1 : event.key === "Home" ? 0 : event.key === "End" ? items().length - 1 : null;
    const next = target === null ? undefined : items()[Math.min(items().length - 1, Math.max(0, target))];
    if (next === undefined) return;
    event.preventDefault();
    o.selectIssue(next.fingerprint);
    const row = items().indexOf(next);
    paged.reveal(row);
    const rows = event.currentTarget;
    requestAnimationFrame(() => rows.querySelectorAll<HTMLButtonElement>(".issue-item")[row]?.focus());
  };
  return (
    <Widget id="issues" class="wide observe" title="Errors" meta={<span>{o.issues() === null ? "" : `${count(items().length)} ${o.issueState()} · last 7 days`}</span>} expandable>
      <div class="observe-toolbar">
        <Segmented label="Issue state" value={o.issueState()} options={[["open", "Open"], ["resolved", "Resolved"]]} onChange={o.filterIssues} />
        <label class="observe-select">
          <span class="ui-sr-only">Introduced in</span>
          <select value={o.introducedIn() ?? ""} onChange={event => o.filterIntroduced(event.currentTarget.value === "" ? null : event.currentTarget.value)}>
            <option value="">Any version</option>
            <For each={introducedVersions()}>{([version, label]) => <option value={version}>Introduced in {label}</option>}</For>
          </select>
        </label>
      </div>
      <Show when={o.issuesError()}>{text => <div class="notice notice-warn" role="status"><span>{text()}</span></div>}</Show>
      <div data-action-feedback tabindex="-1" hidden={o.actionState().kind === "idle" || o.modal() !== null} ref={element => { actionFeedback = element; }}><Show when={o.modal() === null}><ActionStatus state={o.actionState()} /></Show></div>
      <Show when={o.issues() !== null} fallback={o.issuesError() === null ? <Skeleton rows={5} /> : null}>
        <Show when={items().length > 0} fallback={<p class="panel-label observe-empty">{o.issueState() === "open" ? "No open issues in the last 7 days." : "No resolved issues with occurrences in the last 7 days."}</p>}>
          <div class="issue-layout">
            <div class="issue-list" role="listbox" tabindex="-1" aria-label="Issues" onKeyDown={moveSelection}>
              <For each={paged.visible()}>{issue => (
                <button type="button" role="option" class="issue-item" tabindex={o.issueId() === issue.fingerprint ? 0 : -1} aria-selected={o.issueId() === issue.fingerprint ? "true" : "false"} onClick={() => o.selectIssue(issue.fingerprint)}>
                  <span class="issue-item-head">
                    <b>{issue.name}</b>
                    <Show when={issue.operation}>{operation => <span class="op-tag">{operation()}</span>}</Show>
                    <span class="issue-count">{count(issue.occurrences)}</span>
                  </span>
                  <span class="issue-frame mono">{issue.frame ?? "no stack"}</span>
                  <span class="issue-when">last {age(issue.lastAtMs, now())} · first {age(issue.firstAtMs, now())}<Show when={issue.firstVersion}>{version => <> · since <span class="version-tag">{versionName(version())}</span></>}</Show></span>
                </button>
              )}</For>
              <ShowMore hidden={paged.hidden()} noun="issues" onMore={paged.more} />
            </div>
            <div class="issue-detail">
              <Show when={current()}>{issue => <IssueDetail issue={issue()} occurrences={o.occurrences()} occurrencesError={o.occurrencesError()} observe={o} focusFeedback={() => actionFeedback?.focus()} />}</Show>
            </div>
          </div>
        </Show>
      </Show>
    </Widget>
  );
}

function IssueModalBody(props: { readonly fingerprint: string; readonly observe: Observability }): JSX.Element {
  let actionFeedback: HTMLDivElement | undefined;
  const [issueResult, setIssueResult] = createSignal<KeyedResult<IssueSummary> | null>(null);
  const [occurrencesResult, setOccurrencesResult] = createSignal<KeyedResult<Page<Occurrence>> | null>(null);
  const issue = () => keyedValue(issueResult(), props.fingerprint);
  const failure = () => keyedError(issueResult(), props.fingerprint);
  const occurrences = () => keyedValue(occurrencesResult(), props.fingerprint);
  const occurrencesError = () => keyedError(occurrencesResult(), props.fingerprint);
  createEffect(() => ({ id: props.fingerprint, mutation: props.observe.mutation() }), query => {
    const controller = new AbortController();
    void props.observe.read(`/issues/${query.id}`, controller.signal, decodeIssue).then(value => {
      if (!controller.signal.aborted) setIssueResult({ kind: "ok", key: query.id, value });
    }).catch((cause: unknown) => { if (!controller.signal.aborted) setIssueResult({ kind: "error", key: query.id, message: message(cause, "Issue unavailable") }); });
    void props.observe.read(`/issues/${query.id}/occurrences?limit=100`, controller.signal, decodeOccurrences).then(value => {
      if (!controller.signal.aborted) setOccurrencesResult({ kind: "ok", key: query.id, value });
    }).catch((cause: unknown) => { if (!controller.signal.aborted) setOccurrencesResult({ kind: "error", key: query.id, message: message(cause, "Occurrences unavailable") }); });
    return () => controller.abort();
  });
  return (
    <>
      <Show when={failure()}>{text => <div class="notice notice-warn" role="alert"><span>{text()}</span></div>}</Show>
      <div data-action-feedback tabindex="-1" hidden={props.observe.actionState().kind === "idle"} ref={element => { actionFeedback = element; }}><ActionStatus state={props.observe.actionState()} /></div>
      <Show when={issue()} fallback={failure() === null ? <Skeleton rows={6} /> : null}>{value => <IssueDetail issue={value()} occurrences={occurrences()} occurrencesError={occurrencesError()} observe={props.observe} focusFeedback={() => actionFeedback?.focus()} />}</Show>
    </>
  );
}

export function ObserveModal(props: { readonly observe: Observability }): JSX.Element {
  const opener = document.activeElement instanceof HTMLElement && document.activeElement !== document.body ? document.activeElement : undefined;
  return (
    <Show when={props.observe.modal()} keyed>{fingerprint => (
      <Modal title="Issue" label="Issue" onClose={props.observe.closeModal} returnFocus={opener}>
        <IssueModalBody fingerprint={fingerprint} observe={props.observe} />
      </Modal>
    )}</Show>
  );
}
