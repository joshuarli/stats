import { isComparisonWindow } from "../../deployments/compare.ts";
import { usageError } from "../exit.ts";
import { defineCommand } from "../registry.ts";
import { MEASUREMENT_REVISION } from "../revisions.ts";
import { SERVICE_LEVEL_METRICS, SERVICE_WORK_METRICS } from "../../deployments/service-metrics.ts";
import { producerCoverageText, table, timeText } from "../text.ts";
import { readServicePolicyFile } from "../verify/files.ts";
import { EXIT_FOR_SERVICE_VERDICT, verifyService, type ServiceVerdictPayload } from "../verify/service.ts";

export const verifyCommand = defineCommand<ServiceVerdictPayload>({
  name: "verify",
  summary: "decide whether a service deployment changed its resource levels or application work",
  description: [
    "For the offline promotion gate, see `statsctl help verify release`.",
    "Applies a pre-registered policy to the exact before and after windows of one deployment marker and prints a verdict: improved, unchanged, confounded, insufficient-data, insufficient-coverage, pending, or regressed.",
    "Exit codes: 0 improved, 5 pending, insufficient-data or insufficient-coverage, 6 unchanged or confounded, 7 regressed. Missing data is never zero.",
    "--deployment latest resolves once to the newest marker's immutable id.",
    "",
    "Policy file (JSON), schema statsctl-policy/1, strict: schema, id, hypothesis, service, metric, operation, work, direction, minChangePercent, floor, window.",
    `  metric is one of ${SERVICE_LEVEL_METRICS.map(entry => entry.metric).join(", ")} for resource levels, or one of ${SERVICE_WORK_METRICS.map(entry => entry.metric).join(", ")} for application work. Resource-level metrics take no operation or work; application.duration and application.failure take operation; the per-work metrics take operation and work. A work metric is reported only when the counter is complete; a service cgroup resource is divided by work only when one operation owns the service's successful events in that window. application.cpuPerWork and application.ioPerWork are per observed work (producer drops, rejected batches and sequence gaps are not recorded) and are unavailable when a five-minute bucket had no events while the service was up (reason application-gap); a truncated or failed application read makes every application metric insufficient-data (reason application-truncated or application-unavailable).`,
    `  floor is at least the metric's default (${[...SERVICE_LEVEL_METRICS, ...SERVICE_WORK_METRICS].map(entry => `${entry.metric} ${entry.floor}`).join(", ")}). There are no guardrails and no waiting: a window that has not settled is pending (exit 5), so run it again later.`,
    "  insufficient-coverage (exit 5, payload.verdict) means fewer producers reported in a window than expected, so nothing can show the release did not regress. payload.producerCoverage gives expected, reported and missing producers and the window, per side. The expectation is the service's --expected-producers; without one, the after window is held to the fewest producers reporting at any time before the deployment. It replaces improved, unchanged and insufficient-data; a regression in what did arrive still exits 7. CPU and I/O per work are not judged then, because the cgroup includes the missing producers' work.",
    "  The output states that resource levels and per-work ratios are descriptive, not causal. The marker's hosts are compared before and after: host metrics count every process on them, and when the service's cgroup reports in both windows its service.cpu, service.memory, and service.io supersede host.cpu, host.memory, and host.disk, which stay in the response marked supersededBy and which a policy can still target.",
    "",
    "The metric counts only when the change is at least minChangePercent and floor. Moving the wrong way by that much is regressed; a smaller move is unchanged."
  ],
  access: "read",
  options: {
    service: { type: "string", placeholder: "NAME", required: true, description: "service name from `statsctl services`; must match the policy" },
    deployment: { type: "string", placeholder: "ID", required: true, description: "deployment marker id from `statsctl service deployments`, or latest" },
    policy: { type: "string", placeholder: "FILE", required: true, description: "policy JSON file, e.g. bench/policies/<id>.json" },
    window: { type: "string", placeholder: "SPAN", description: "comparison window, 1h, 6h, or 24h; defaults to the policy's window and may not differ from it" }
  },
  examples: ["statsctl verify --service stats-node --deployment latest --policy bench/policies/service-example.json --json"],
  limitations: [
    "One read, no waiting: a window that has not settled is pending, so run it again later.",
    "Resource levels and per-work ratios are descriptive, not causal. The policy should be committed before the deployment."
  ],
  async run(context) {
    const serviceName = context.option("service")!;
    const policy = readServicePolicyFile(context.option("policy")!);
    if (policy.service !== serviceName) throw usageError(`the policy is for service ${policy.service}, not ${serviceName}`);
    const windowSpan = context.option("window") ?? policy.window;
    if (!isComparisonWindow(windowSpan) || windowSpan !== policy.window) throw usageError(`--window must match the policy's pre-registered window ${policy.window}`);
    const payload = await verifyService(context.http, context.now(), policy, context.option("deployment")!);
    return {
      project: serviceName,
      windows: [{ fromMs: payload.spec.before.fromMs, toMs: payload.spec.before.toMs }, { fromMs: payload.spec.after.fromMs, toMs: payload.spec.after.toMs }],
      measurementRevision: MEASUREMENT_REVISION,
      warnings: [{ code: "resource-levels-and-work", message: payload.caveat }],
      identities: { deploymentIds: [payload.deployment.id], versionIds: [...new Set([...payload.spec.before.versionIds, ...payload.spec.after.versionIds])] },
      payload,
      exit: EXIT_FOR_SERVICE_VERDICT[payload.verdict]
    };
  },
  render(payload) {
    const { target } = payload;
    return [
      `service verdict ${payload.verdict} (exit ${EXIT_FOR_SERVICE_VERDICT[payload.verdict]}) for policy ${payload.policy.id}`,
      `hypothesis: ${payload.policy.hypothesis}`,
      `service ${payload.policy.service}, deployment ${payload.deployment.id}${payload.deployment.requested === "latest" ? " (resolved from latest)" : ""}, window ${payload.window}`,
      `before [${timeText(payload.spec.before.fromMs)}, ${timeText(payload.spec.before.toMs)})`,
      `after  [${timeText(payload.spec.after.fromMs)}, ${timeText(payload.spec.after.toMs)})`,
      ...table([
        ["target", "direction", "before", "after", "delta", "percent", "verdict"],
        [target.metric, target.direction, number(target.before), number(target.after), number(target.delta), number(target.deltaPercent), target.verdict]
      ]),
      ...(payload.producerCoverage === null ? ["producer coverage: the origin could not provide it"] : [
        `producer coverage before: ${producerCoverageText(payload.producerCoverage.before)}`,
        `producer coverage after: ${producerCoverageText(payload.producerCoverage.after)}`
      ]),
      "sources:",
      ...table(payload.sources.map(item => [`  ${item.source}`, item.status, item.detail])),
      ...(payload.reasons.length > 0 ? ["reasons:", ...payload.reasons.map(reason => `  ${reason.code}: ${reason.message}`)] : []),
      `caveat: ${payload.caveat}`
    ];
  }
});

function number(value: number | null): string {
  return value === null ? "unavailable" : String(Number(value.toFixed(4)));
}
