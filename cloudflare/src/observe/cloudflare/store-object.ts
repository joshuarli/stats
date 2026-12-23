import type { PlatformTelemetry } from "../../../../packages/platform-bridge/src/contract.ts";
import { DurableObject } from "cloudflare:workers";
import type { Artifact, ObservedRollout, OutcomeEvent, Preparation, VersionLabel } from "../core/model.ts";
import type { ExternalEvent, ExternalFilter, ExternalIngest, ExternalProducers, ExternalRead, IntervalFrame, ProducerPackage } from "../ingest/model.ts";
import { initializeStore, KEEP_ALL_COUNTING, type CountingPolicy, type Exploration, type IngestResult, type ObjectMethods, type IssueState, type IssueSummary, type Occurrence, type Page, type RolloutImpact, type RolloutResult, type StatsWindow, type TraceDetail, type TraceFilter, type TracePage, type WindowQuery, type ExternalOperationsWindow } from "../core/store.ts";
import type { ProfileWindow } from "../core/profile.ts";
import { createObserveService, type ArtifactOutcome, type MaintainedService, type ObserveService, type ServiceHealth } from "../core/service.ts";
import { CLEANUP_INTERVAL_MS } from "../core/limits.ts";
import { POLICIES } from "../core/policies.ts";
import { CloudflareSql } from "../../cloudflare/sql.ts";
import { handleMaintenance } from "../../core/export/http.ts";
import { initializeMaintenance } from "../../core/export/maintenance.ts";
import { maintenanceState } from "../../core/export/snapshot.ts";
import { APPLICATION_SNAPSHOT_POLICY } from "../application/schema.ts";
import type { IncidentRead } from "../application/incident-model.ts";
import type { ApplicationSummaryRead, ApplicationTelemetry } from "../application/telemetry.ts";
import type { WorkloadQuery, WorkloadRead } from "../application/workloads.ts";

export interface ObserveEnv {
  readonly STORE: DurableObjectNamespace<ObservationStore>;
  readonly TEST_IDLE_FLUSH_MS?: string;
  readonly OBSERVE_LOCAL_SERVICES?: string;
}

function policyOf(name: string | undefined): CountingPolicy {
  if (name === undefined) throw new Error("observation store has no service name");
  return (POLICIES as Readonly<Record<string, CountingPolicy>>)[name] ?? KEEP_ALL_COUNTING;
}

export class ObservationStore extends DurableObject<ObserveEnv> implements ObserveService {
  private readonly service: MaintainedService;
  private readonly db: CloudflareSql;

  constructor(ctx: DurableObjectState, env: ObserveEnv) {
    super(ctx, env);
    const db = new CloudflareSql(ctx.storage);
    this.db = db;
    this.service = createObserveService(db, { now: () => Date.now(), databaseBytes: () => db.databaseBytes() }, () => policyOf(ctx.id.name));
    void ctx.blockConcurrencyWhile(async () => { initializeStore(db); initializeMaintenance(db); });
  }

  private assertOpen(): void {
    if (maintenanceState(this.db) !== "open") throw new Error("observation store is paused for maintenance");
  }

  override async fetch(request: Request): Promise<Response> {
    const maintained = await handleMaintenance(request, new URL(request.url).pathname, {
      name: `observe:${this.ctx.id.name ?? ""}`, sql: this.db, now: () => Date.now(),
      snapshotPolicy: APPLICATION_SNAPSHOT_POLICY,
      alarmAtMs: () => this.ctx.storage.getAlarm(),
      rearm: () => this.ctx.storage.setAlarm(Date.now())
    });
    return maintained ?? Response.json({ error: { code: "not_found", message: "unknown store route" } }, { status: 404 });
  }

  async ingest(preparations: readonly Preparation[], outcomes: readonly OutcomeEvent[], counts: readonly unknown[], flush?: unknown, captureOperations = false): Promise<IngestResult> {
    this.assertOpen();
    const result = this.service.ingest(preparations, outcomes, counts, flush, captureOperations);
    if ((result.accepted > 0 || counts.length > 0 || (flush ?? null) !== null) && await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(Date.now() + CLEANUP_INTERVAL_MS);
    return result;
  }

  override async alarm(): Promise<void> {
    if (maintenanceState(this.db) !== "open") return;
    const { nextAtMs } = this.service.cleanup();
    if (nextAtMs !== null) await this.ctx.storage.setAlarm(nextAtMs);
  }

  async ensureCleanup(): Promise<void> {
    if (await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(Date.now());
  }

  async rollouts(rollouts: readonly ObservedRollout[], labels: readonly VersionLabel[]): Promise<RolloutResult> { this.assertOpen(); return this.service.rollouts(rollouts, labels); }
  async impact(rolloutId: string): Promise<RolloutImpact | null> { return this.service.impact(rolloutId); }
  async issues(filter: { readonly state?: IssueState; readonly introducedIn?: string; readonly cursor?: string; readonly limit?: number }): Promise<Page<IssueSummary>> { return this.service.issues(filter); }
  async issue(fingerprint: string): Promise<IssueSummary | null> { return this.service.issue(fingerprint); }
  async occurrences(fingerprint: string, filter: { readonly cursor?: string; readonly limit?: number }): Promise<Page<Occurrence>> { return this.service.occurrences(fingerprint, filter); }
  async setIssueState(fingerprint: string, state: IssueState): Promise<boolean> { this.assertOpen(); return this.service.setIssueState(fingerprint, state); }
  async explore(filter: { readonly fromMs?: number; readonly toMs?: number; readonly route?: string }): Promise<Exploration> { return this.service.explore(filter); }
  async objects(filter: { readonly fromMs?: number; readonly toMs?: number }): Promise<ObjectMethods> { return this.service.objects(filter); }
  async window(query: WindowQuery): Promise<StatsWindow> { return this.service.window(query); }
  async profile(filter: { readonly fromMs?: number; readonly toMs?: number }): Promise<ProfileWindow> { return this.service.profile(filter); }
  async traces(filter: TraceFilter): Promise<TracePage> { return this.service.traces(filter); }
  async trace(traceId: string): Promise<TraceDetail | null> { return this.service.trace(traceId); }
  async health(): Promise<ServiceHealth> { return this.service.health(); }
  async artifact(artifact: Artifact): Promise<ArtifactOutcome> { this.assertOpen(); return this.service.artifact(artifact); }
  async ingestExternal(service: string, events: readonly ExternalEvent[], frames?: readonly IntervalFrame[], producer?: ProducerPackage): Promise<ExternalIngest> {
    this.assertOpen();
    const result = await this.service.ingestExternal(service, events, frames, producer);
    if (result.ok && result.accepted > 0 && await this.ctx.storage.getAlarm() === null) await this.ctx.storage.setAlarm(Date.now() + CLEANUP_INTERVAL_MS);
    return result;
  }
  async external(service: string, filter: ExternalFilter): Promise<ExternalRead> { return this.service.external(service, filter); }
  async externalProducers(service: string): Promise<ExternalProducers> { return this.service.externalProducers(service); }
  async incident(service: string): Promise<IncidentRead> { return this.service.incident(service); }
  async externalOperations(service: string, filter: Pick<ExternalFilter, "fromMs" | "toMs">): Promise<ExternalOperationsWindow> { return this.service.externalOperations(service, filter); }
  async workloads(service: string, query: WorkloadQuery): Promise<WorkloadRead> { return this.service.workloads(service, query); }
  async applicationTelemetry(service: string, filter: Pick<ExternalFilter, "fromMs" | "toMs">): Promise<ApplicationTelemetry> { return this.service.applicationTelemetry(service, filter); }
  async platformTelemetry(service: string, filter: Pick<ExternalFilter, "fromMs" | "toMs">): Promise<PlatformTelemetry> { return this.service.platformTelemetry(service, filter); }
  async applicationSummary(service: string, filter: Pick<ExternalFilter, "fromMs" | "toMs">): Promise<ApplicationSummaryRead> { return this.service.applicationSummary(service, filter); }
}
