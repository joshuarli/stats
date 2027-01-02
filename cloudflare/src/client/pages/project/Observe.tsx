import { createEffect, createMemo, createSignal } from "solid-js";
import type { ActionState } from "@laputa-systems/ui-dashboard/feedback";
import { ApiFailure, failureForResponse } from "../../api";
import { readParam, writeParam } from "../../urlState";
import { decodeIssues, decodeOccurrences } from "../../../observe/client/decode";
import type { IssueState, IssueSummary, Occurrence, Page } from "../../../observe/core/store";
import { VERSION } from "../../../observe/core/model";
import "./observe.css";

const FINGERPRINT = /^[0-9a-f]{64}$/u;
export const MOMENT = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit", second: "2-digit" });

export type ObserveRead = <T>(path: string, signal: AbortSignal, decode: (value: unknown) => T) => Promise<T>;

function observeBase(service: string): string {
  return `/api/observe/${encodeURIComponent(service)}`;
}

async function readFrom<T>(base: string, path: string, signal: AbortSignal, decode: (value: unknown) => T): Promise<T> {
  let response: Response;
  try { response = await fetch(`${base}${path}`, { signal, credentials: "same-origin", cache: "no-store" }); }
  catch (cause) { throw new ApiFailure(0, "The observability collector could not be reached", cause); }
  if (!response.ok) throw await failureForResponse(response, `The observability collector is unavailable (${response.status})`);
  try { return decode(await response.json()); }
  catch (cause) { throw new ApiFailure(0, "The observability collector sent an invalid response", cause); }
}

export function message(error: unknown, fallback: string): string {
  return error instanceof Error ? error.message : fallback;
}

export type KeyedResult<T> =
  | { readonly kind: "ok"; readonly key: string; readonly value: T }
  | { readonly kind: "error"; readonly key: string; readonly message: string };

export function keyedValue<T>(result: KeyedResult<T> | null, key: string | null): T | null {
  return key !== null && result?.kind === "ok" && result.key === key ? result.value : null;
}

export function keyedError<T>(result: KeyedResult<T> | null, key: string | null): string | null {
  return key !== null && result?.kind === "error" && result.key === key ? result.message : null;
}

function parseModal(value: string | null): string | null {
  const match = value === null ? null : /^issue:([0-9a-f]{64})$/u.exec(value);
  return match?.[1] ?? null;
}

export function createObservability(service: string, refreshKey: () => string, errorsOpen: () => boolean) {
  const base = observeBase(service);
  const read: ObserveRead = (path, signal, decode) => readFrom(base, path, signal, decode);
  const [modal, setModal] = createSignal<string | null>(parseModal(readParam("modal")));
  const [issueResult, setIssueResult] = createSignal<KeyedResult<Page<IssueSummary>> | null>(null);
  const [occurrencesResult, setOccurrencesResult] = createSignal<KeyedResult<Page<Occurrence>> | null>(null);
  const [actionState, setActionState] = createSignal<ActionState>({ kind: "idle" });
  const [issueState, setIssueState] = createSignal<IssueState>(readParam("issues") === "resolved" ? "resolved" : "open");
  const initialIntroduced = readParam("introduced");
  const [introducedIn, setIntroducedIn] = createSignal<string | null>(initialIntroduced !== null && VERSION.test(initialIntroduced) ? initialIntroduced : null);
  const initialIssue = readParam("issue");
  const [issueId, setIssueId] = createSignal<string | null>(initialIssue !== null && FINGERPRINT.test(initialIssue) ? initialIssue : null);
  const [mutation, setMutation] = createSignal(0);
  const issueKey = () => `${issueState()}:${introducedIn() ?? ""}`;
  const issues = createMemo(() => keyedValue(issueResult(), issueKey()));
  const issuesError = createMemo(() => keyedError(issueResult(), issueKey()));
  const occurrences = createMemo(() => keyedValue(occurrencesResult(), issueId()));
  const occurrencesError = createMemo(() => keyedError(occurrencesResult(), issueId()));

  createEffect(() => ({ key: issueKey(), tick: refreshKey(), state: issueState(), introduced: introducedIn(), mutation: mutation(), enabled: errorsOpen() || modal() !== null }), query => {
    if (!query.enabled) return;
    const controller = new AbortController();
    void read(`/issues?${new URLSearchParams({ state: query.state, limit: "100", ...(query.introduced === null ? {} : { introducedIn: query.introduced }) })}`, controller.signal, decodeIssues).then(nextIssues => {
      if (controller.signal.aborted) return;
      setIssueResult({ kind: "ok", key: query.key, value: nextIssues });
      if (issueId() === null || !nextIssues.items.some(issue => issue.fingerprint === issueId())) selectIssue(nextIssues.items[0]?.fingerprint ?? null, false);
    }).catch((cause: unknown) => { if (!controller.signal.aborted) setIssueResult({ kind: "error", key: query.key, message: message(cause, "The observability collector is unavailable") }); });
    return () => controller.abort();
  });

  createEffect(() => ({ id: issueId(), tick: refreshKey(), mutation: mutation(), active: errorsOpen() }), query => {
    if (!query.active) return;
    if (query.id === null) { setOccurrencesResult(null); return; }
    const controller = new AbortController();
    const id = query.id;
    void read(`/issues/${id}/occurrences?limit=100`, controller.signal, decodeOccurrences).then(value => {
      if (controller.signal.aborted) return;
      setOccurrencesResult({ kind: "ok", key: id, value });
    }).catch((cause: unknown) => { if (!controller.signal.aborted) setOccurrencesResult({ kind: "error", key: id, message: message(cause, "Occurrences unavailable") }); });
    return () => controller.abort();
  });

  function selectIssue(id: string | null, remember = true): void {
    if (remember && id !== issueId() && !resolving()) setActionState({ kind: "idle" });
    setIssueId(id);
    if (remember) writeParam("issue", id);
  }
  const filterIssues = (value: IssueState) => { setIssueState(value); writeParam("issues", value === "open" ? null : value); selectIssue(null, false); };
  const filterIntroduced = (value: string | null) => { setIntroducedIn(value); writeParam("introduced", value); selectIssue(null, false); };
  const closeModal = () => { setModal(null); writeParam("modal", null); };
  const [resolving, setResolving] = createSignal(false);
  const changeState = async (fingerprint: string, state: IssueState) => {
    if (resolving()) return;
    setResolving(true);
    setActionState({ kind: "pending", message: state === "resolved" ? "Resolving issue…" : "Reopening issue…" });
    try {
      const response = await fetch(`${base}/issues/${fingerprint}/state`, { method: "POST", credentials: "same-origin", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ state }) });
      if (!response.ok) throw await failureForResponse(response, `Could not mark the issue ${state} (${response.status})`);
      setActionState({ kind: "succeeded", message: state === "resolved" ? "Issue resolved." : "Issue reopened." });
      setMutation(value => value + 1);
    } catch (cause) {
      setActionState({ kind: "failed", message: message(cause, "Could not change the issue") });
    } finally {
      setResolving(false);
    }
  };

  return { read, modal, closeModal, mutation, issues, issuesError, occurrencesError, actionState, issueState, filterIssues, introducedIn, filterIntroduced, issueId, selectIssue, occurrences, changeState, resolving };
}

export type Observability = ReturnType<typeof createObservability>;

export function versionName(version: string): string {
  return version.length > 12 ? version.slice(0, 8) : version;
}
