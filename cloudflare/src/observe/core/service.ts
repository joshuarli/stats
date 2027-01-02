import {
  cleanup, ingestExternal, readExternalProducers, issueOccurrences, latestFrames, listIssues, nextCleanupAt, readExternalEvents, readIssue, setIssueState,
  type CleanupResult, type IssueState, type IssueSummary, type Occurrence, type Page, type ExternalOperationsWindow
} from "./store.ts";
import { representativeFrame } from "./grouping.ts";
import { receiveEvents } from "../ingest/failures.ts";
import type { ExternalEvent, ExternalFilter, ExternalIngest, ExternalProducers, ExternalRead, IntervalFrame, ProducerPackage } from "../ingest/model.ts";
import type { SqlStatements } from "../../core/sql.ts";
import { readIncident, type ServiceExpectation } from "../application/incident.ts";
import type { IncidentRead } from "../application/incident-model.ts";
import { evaluateExternalOperations, readApplicationSummaryTimed, readApplicationTelemetry, readExternalOperations, type ApplicationSummaryRead, type ApplicationTelemetry } from "../application/telemetry.ts";
import { readWorkloads, type WorkloadQuery, type WorkloadRead } from "../application/workloads.ts";

/** Lets the event loop serve other work before a long read goes on. */
const yieldLoop = () => new Promise<void>(resolve => setTimeout(resolve, 0));

export interface ObserveService {
  issues(filter: { readonly state?: IssueState; readonly introducedIn?: string; readonly cursor?: string; readonly limit?: number }): Promise<Page<IssueSummary>>;
  issue(fingerprint: string): Promise<IssueSummary | null>;
  occurrences(fingerprint: string, filter: { readonly cursor?: string; readonly limit?: number }): Promise<Page<Occurrence>>;
  setIssueState(fingerprint: string, state: IssueState): Promise<boolean>;
  ingestExternal(service: string, events: readonly ExternalEvent[], frames?: readonly IntervalFrame[], producer?: ProducerPackage): Promise<ExternalIngest>;
  external(service: string, filter: ExternalFilter): Promise<ExternalRead>;
  externalProducers(service: string): Promise<ExternalProducers>;
  incident(service: string, expectation?: ServiceExpectation): Promise<IncidentRead>;
  externalOperations(service: string, filter: Pick<ExternalFilter, "fromMs" | "toMs">): Promise<ExternalOperationsWindow>;
  workloads(service: string, query: WorkloadQuery): Promise<WorkloadRead>;
  applicationTelemetry(service: string, filter: Pick<ExternalFilter, "fromMs" | "toMs">): Promise<ApplicationTelemetry>;
  applicationSummary(service: string, filter: Pick<ExternalFilter, "fromMs" | "toMs">): Promise<ApplicationSummaryRead>;
}

export interface MaintainedService extends ObserveService {
  cleanup(): { readonly cleaned: CleanupResult; readonly nextAtMs: number | null };
}

export interface ServiceClock {
  readonly now: () => number;
}

export function createObserveService(db: SqlStatements, clock: ServiceClock): MaintainedService {
  const withLatestFrame = (issue: IssueSummary): IssueSummary => ({ ...issue, frame: representativeFrame(latestFrames(db, clock.now(), issue.fingerprint)) ?? issue.frame });
  return {
    issues: async filter => {
      const page = listIssues(db, clock.now(), filter);
      return { ...page, items: page.items.map(withLatestFrame) };
    },
    issue: async fingerprint => {
      const issue = readIssue(db, clock.now(), fingerprint);
      return issue === null ? null : withLatestFrame(issue);
    },
    occurrences: async (fingerprint, filter) => issueOccurrences(db, clock.now(), fingerprint, filter),
    setIssueState: async (fingerprint, state) => setIssueState(db, clock.now(), fingerprint, state),
    ingestExternal: async (service, events, frames = [], producer) => ingestExternal(db, service, await receiveEvents(service, events), clock.now(), frames, producer),
    external: async (service, filter) => readExternalEvents(db, service, clock.now(), filter),
    externalProducers: async service => readExternalProducers(db, service, clock.now()),
    incident: async (service, expectation) => readIncident(db, service, clock.now(), expectation),
    externalOperations: async (service, filter) => {
      const read = readExternalOperations(db, service, clock.now(), filter);
      // The read took one consistent snapshot; evaluating it needs none of the store, so the loop serves other work between the two halves.
      await yieldLoop();
      return evaluateExternalOperations(read);
    },
    workloads: (service, query) => readWorkloads(db, service, clock.now(), query, yieldLoop),
    applicationTelemetry: async (service, filter) => readApplicationTelemetry(db, service, clock.now(), filter),
    applicationSummary: async (service, filter) => readApplicationSummaryTimed(db, service, clock.now(), filter, () => performance.now()),
    cleanup: () => {
      const now = clock.now();
      const cleaned = cleanup(db, now);
      return { cleaned, nextAtMs: nextCleanupAt(db, now, cleaned) };
    }
  };
}
