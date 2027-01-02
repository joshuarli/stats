import { verifyReleaseCommand } from "./verify-release.ts";
import { Registry } from "../registry.ts";
import { backupExportCommand, backupFenceCommand, backupImportCommand, backupObjectsCommand, backupStatusCommand } from "./backup.ts";
import { checkHostsCommand, hostRetireCommand, hostsCommand } from "./hosts.ts";
import { initCommand } from "./init.ts";
import { nativeSeriesCommand } from "./native-series.ts";
import { observeApplicationCommand } from "./observe.ts";
import { servicesUsageCommand } from "./services-usage.ts";
import { deployMarkCommand, serviceCheckCommand, serviceCreateCommand, serviceUpdateCommand, serviceDeploymentsCommand, serviceInspectCommand, servicesCommand, serviceTokenRevokeCommand, serviceTokenRotateCommand } from "./services.ts";
import { verifyCommand } from "./verify.ts";

export const REGISTRY = new Registry([initCommand, nativeSeriesCommand, observeApplicationCommand, hostsCommand, hostRetireCommand, checkHostsCommand, verifyCommand, verifyReleaseCommand, deployMarkCommand, servicesCommand, servicesUsageCommand, serviceCreateCommand, serviceUpdateCommand, serviceInspectCommand, serviceDeploymentsCommand, serviceTokenRotateCommand, serviceTokenRevokeCommand, serviceCheckCommand, backupObjectsCommand, backupStatusCommand, backupFenceCommand, backupExportCommand, backupImportCommand]);
