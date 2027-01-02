import { verifyReleaseCommand } from "./verify-release.ts";
import { Registry } from "../registry.ts";
import { backupExportCommand, backupFenceCommand, backupImportCommand, backupObjectsCommand, backupStatusCommand } from "./backup.ts";
import { compareCommand } from "./compare.ts";
import { costCommand } from "./cost.ts";
import { deploymentsCommand } from "./deployments.ts";
import { healthCommand } from "./health.ts";
import { checkHostsCommand, hostRetireCommand, hostsCommand } from "./hosts.ts";
import { initCommand } from "./init.ts";
import { nativeSeriesCommand } from "./native-series.ts";
import { observeApplicationCommand, observeDeploymentCommand, observeIssuesCommand, observeOperationsCommand, observeRoutesCommand, observeTracesCommand } from "./observe.ts";
import { observeRolloutsCommand } from "./observe-rollouts.ts";
import { projectsCommand } from "./projects.ts";
import { servicesUsageCommand } from "./services-usage.ts";
import { deployMarkCommand, serviceCheckCommand, serviceCreateCommand, serviceUpdateCommand, serviceDeploymentsCommand, serviceInspectCommand, servicesCommand, serviceTokenRevokeCommand, serviceTokenRotateCommand } from "./services.ts";
import { snapshotCommand } from "./snapshot.ts";
import { verifyCommand } from "./verify.ts";

export const REGISTRY = new Registry([initCommand, projectsCommand, healthCommand, nativeSeriesCommand, costCommand, snapshotCommand, deploymentsCommand, compareCommand, observeOperationsCommand, observeApplicationCommand, observeRoutesCommand, observeTracesCommand, observeIssuesCommand, observeDeploymentCommand, observeRolloutsCommand, hostsCommand, hostRetireCommand, checkHostsCommand, verifyCommand, verifyReleaseCommand, deployMarkCommand, servicesCommand, servicesUsageCommand, serviceCreateCommand, serviceUpdateCommand, serviceInspectCommand, serviceDeploymentsCommand, serviceTokenRotateCommand, serviceTokenRevokeCommand, serviceCheckCommand, backupObjectsCommand, backupStatusCommand, backupFenceCommand, backupExportCommand, backupImportCommand]);
