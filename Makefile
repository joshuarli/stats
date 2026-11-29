.DEFAULT_GOAL := check

STATS_DOMAIN ?= stats.17166969.xyz
STATS_URL ?= https://$(STATS_DOMAIN)
SECRETS_FILE ?=
SSH ?= local
STUFF ?= stuff
ORANGE_HOST ?= lisa
NATIVE_DEPLOY ?= deploy/native/deploy.sh
export STATS_DOMAIN
export STATS_URL

.PHONY: dev dev-doctor bench-dev
dev: work-ready node-ready
	cd cloudflare && TMPDIR='$(CURDIR)/.work/tmp' node scripts/dev.ts $(DEV_ARGS)

dev-doctor: node-ready
	node cloudflare/scripts/dev-doctor.ts --check

bench-dev: work-ready node-ready
	TMPDIR='$(CURDIR)/.work/tmp' node cloudflare/bench/dev-loop.ts $(BENCH_ARGS)

.PHONY: test-ci dev orange-dev orange-ready orange-pilot orange-test native-test work-ready node-ready auth-ready fixtures fixtures-write ingest-bench smoke-local dev-local reset-local integration-local integration-producer bench-local profile-local profile-test observe-bundle agent-e2e node-e2e agent-test agent-build agent-build-macos add-host add-host-check cloudflare-test cloudflare-check dashboard-test dashboard-bench lint worker-check worker-bundle observe-deploy observe-sourcemap worker-deploy stats-deploy stats-deploy-check native-deploy native-deploy-check orange-deploy orange-deploy-check worker-test deploy deploy-hosts push-hosts deploy-threadripper node-deploy smoke-deployed release release-artifacts build-statsctl publish-producer publish-producer-crate test check preview
work-ready:
	@set -eu; \
	exclude="$$(git rev-parse --git-path info/exclude)"; \
	mkdir -p "$$(dirname "$$exclude")"; \
	if ! rg -qx '\.work/' "$$exclude" 2>/dev/null; then printf '\n.work/\n' >> "$$exclude"; fi; \
	git check-ignore -q .work/tmp; \
	mkdir -p '$(CURDIR)/.work/tmp'

node-ready:
	@set -eu; \
	test "$$(node --version)" = "v$$(cat .node-version)" || { echo 'use the Node version in .node-version' >&2; exit 1; }; \
	test "$$(pnpm --version)" = "$$(node -p 'require("./package.json").packageManager.split("@")[1]')" || { echo 'use the pnpm version in package.json' >&2; exit 1; }

orange-ready: node-ready
	cd deploy/orange && pnpm install --frozen-lockfile

orange-dev: work-ready orange-ready worker-bundle observe-bundle
	TMPDIR='$(CURDIR)/.work/tmp' node --experimental-strip-types deploy/orange/dev.mts

orange-pilot: work-ready orange-ready worker-bundle observe-bundle
	TMPDIR='$(CURDIR)/.work/tmp' node --experimental-strip-types --test deploy/orange/pilot.test.mts

orange-test: work-ready orange-ready worker-bundle observe-bundle
	TMPDIR='$(CURDIR)/.work/tmp' node --experimental-strip-types --test --test-concurrency=1 $(wildcard deploy/orange/*.test.mts deploy/orange/qualification/*.test.mts)

.PHONY: native-test
native-test: work-ready node-ready
	TMPDIR='$(CURDIR)/.work/tmp' node --experimental-strip-types --test $(wildcard deploy/native/*.test.mts)

fixtures: node-ready
	node scripts/check-fixtures.mjs

fixtures-write: work-ready node-ready
	node scripts/fixture-sources.mjs --write
	cd agent && STATS_WRITE_FIXTURES=1 TMPDIR='$(CURDIR)/.work/tmp' cargo test --test conformance the_encoder_reproduces_every_golden_frame_from_its_semantic_source
	cd cloudflare && STATS_WRITE_FIXTURES=1 node --experimental-strip-types --test test/ingest/acks.test.ts
	node scripts/check-fixtures.mjs

agent-test: work-ready
	cd agent && TMPDIR='$(CURDIR)/.work/tmp' cargo test --all-targets

agent-build: work-ready
	TMPDIR='$(CURDIR)/.work/tmp' agent/scripts/build-static.sh

agent-build-macos: work-ready
	cd agent && TMPDIR='$(CURDIR)/.work/tmp' cargo build --release

add-host-check:
	@test -n '$(NAME)' || { echo 'usage: make add-host NAME=<label> [SSH=<user@host>|local]' >&2; exit 2; }

add-host: add-host-check
	@set -eu; \
	if [ '$(SSH)' = local ]; then os=$$(uname -s); else \
	  os=$$(ssh $${SSH_OPTS:--o BatchMode=yes -o ConnectTimeout=10} -- '$(SSH)' uname -s); \
	fi; \
	case "$$os" in \
	  Darwin) build=agent-build-macos ;; \
	  Linux) build=agent-build ;; \
	  *) echo "add-host: $(SSH) reported '$$os'; expected Darwin or Linux" >&2; exit 1 ;; \
	esac; \
	$(MAKE) --no-print-directory "$$build"; \
	deploy/add-host.sh '$(NAME)' '$(SSH)'

cloudflare-test: work-ready orange-ready
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry typecheck
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry test

dashboard-test: work-ready
	@test -z "$$(git ls-files '*.png')" || { echo 'PNG files must not be tracked; use webp' >&2; git ls-files '*.png' >&2; exit 1; }
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry build:all
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry test:ui

dashboard-bench: work-ready node-ready
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry build
	@set -eu; \
	PREVIEW_PROFILE=legacy TMPDIR='$(CURDIR)/.work/tmp' node cloudflare/scripts/preview.mjs > .work/tmp/preview-bench.log 2>&1 & \
	pid=$$!; \
	trap 'kill $$pid 2>/dev/null || true' EXIT; \
	node -e 'const url = (process.env.BASE ?? `http://127.0.0.1:$${process.env.PREVIEW_PORT ?? 4174}`) + "/api/v1/hosts"; const deadline = Date.now() + 10000; (async () => { while (Date.now() < deadline) { try { const r = await fetch(url); if (r.ok) process.exit(0); } catch {} await new Promise(r => setTimeout(r, 25)); } console.error("preview did not become ready:", url); process.exit(1); })();'; \
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry exec node scripts/bench-ui.mjs $(BENCH_ARGS)

preview: work-ready node-ready
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry build
	TMPDIR='$(CURDIR)/.work/tmp' node cloudflare/scripts/preview.mjs

lint: node-ready
	pnpm --filter @stats/telemetry lint
	pnpm --dir cloudflare exec oxlint --type-aware '$(CURDIR)/deploy/orange/command.mts' '$(CURDIR)/deploy/orange/deploy.mts' '$(CURDIR)/deploy/orange/standby-deploy.mts' '$(CURDIR)/deploy/orange/app-release.mts' '$(CURDIR)/deploy/orange/recovery/check-capabilities.mts'

auth-ready:
	ssh '$(ORANGE_HOST)' 'test -x /opt/openorange/bin/oo && doas -n true'

worker-check: node-ready
	cd cloudflare && pnpm build && cf -q deploy --prebuilt --dry-run --mode production
	cd cloudflare && pnpm run build:observe && cd observe-worker && cf -q deploy --prebuilt --dry-run --mode production

.PHONY: cloudflare-check
cloudflare-check: worker-check

worker-bundle: node-ready
	cd cloudflare && pnpm build

observe-bundle: node-ready
	cd cloudflare && pnpm run build:observe

observe-deploy:
	@echo 'Cloudflare deployment is retired: this tree authenticates through the tailnet gateway; see docs/openorange.md' >&2; exit 1

.PHONY: stats-deploy-check native-deploy-check
stats-deploy-check native-deploy-check: work-ready node-ready
	$(NATIVE_DEPLOY) --check

.PHONY: stats-deploy native-deploy worker-deploy
stats-deploy native-deploy worker-deploy: work-ready node-ready
	$(NATIVE_DEPLOY)

.PHONY: orange-deploy-check orange-deploy
orange-deploy-check: work-ready orange-ready
	deploy/orange/deploy.sh --check '$(ORANGE_HOST)'

orange-deploy: work-ready orange-ready
	deploy/orange/deploy.sh '$(ORANGE_HOST)'

.PHONY: standby-deploy-check standby-deploy
standby-deploy-check: work-ready node-ready
	node --experimental-strip-types deploy/orange/standby-deploy.mts --check

standby-deploy: work-ready node-ready
	node --experimental-strip-types deploy/orange/standby-deploy.mts

observe-sourcemap: node-ready
	@test -n '$(VERSION)' || { echo 'VERSION is the stats Worker version ID' >&2; exit 1; }
	cd cloudflare && OBSERVE_URL='$(STATS_URL)/api/observe/stats' pnpm -s observe sourcemap '$(VERSION)' .cloudflare/output/v0/workers/default/bundle/index.js.map

worker-test: work-ready node-ready
	@test -z "$$(git ls-files '*.png')" || { echo 'PNG files must not be tracked; use webp' >&2; git ls-files '*.png' >&2; exit 1; }
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry test:all

deploy: work-ready node-ready
	@$(MAKE) --no-print-directory stats-deploy-check
	@scripts/step.sh 'fixtures' $(MAKE) --no-print-directory fixtures
	@scripts/step.sh 'worker tests' $(MAKE) --no-print-directory worker-test
	@scripts/step.sh 'agent tests' $(MAKE) --no-print-directory agent-test
	@scripts/step.sh 'agent build' $(MAKE) --no-print-directory agent-build
	@$(MAKE) --no-print-directory worker-deploy
	@$(MAKE) --no-print-directory push-hosts

deploy-hosts: agent-test agent-build
	@$(MAKE) --no-print-directory push-hosts

push-hosts:
	@set -eu; \
	hosts="$$(jaq -er '.hosts | keys[]' deploy/hosts.json)"; \
	test -n "$$hosts" || { echo 'no hosts in deploy/hosts.json' >&2; exit 1; }; \
	for host in $$hosts; do deploy/deploy-host.sh "$$host"; done

deploy-host-%: agent-test agent-build
	deploy/deploy-host.sh '$*'

rollback-host-%:
	deploy/deploy-host.sh '$*' --rollback

deploy-threadripper: deploy-host-threadripper

ingest-bench: work-ready node-ready
	TMPDIR='$(CURDIR)/.work/tmp' bench/ingest.sh

bench-local: work-ready node-ready
	@cd cloudflare && pnpm -s build >&2 && pnpm -s run build:observe >&2 && TMPDIR='$(CURDIR)/.work/tmp' node bench/local.ts

smoke-deployed:
	STATS_URL='$(STATS_URL)' deploy/deployed-smoke.sh

smoke-local: work-ready node-ready worker-bundle observe-bundle
	cd cloudflare && TMPDIR='$(CURDIR)/.work/tmp' node scripts/local-stack.mjs run -- ../deploy/deployed-smoke.sh

dev-local: dev

reset-local: work-ready node-ready
	cd cloudflare && TMPDIR='$(CURDIR)/.work/tmp' node scripts/dev.ts --reset

profile-local: work-ready node-ready worker-bundle observe-bundle
	@test -n '$(PRODUCER)' || { echo 'usage: make profile-local PRODUCER=<built output dir> [SERVICE=<name>] [WORKLOAD=<script>] [DAILY=<runs/day>] [PRODUCER_VARS="NAME=VALUE ..."] [PROFILE_ARGS=...]' >&2; exit 2; }
	cd cloudflare && TMPDIR='$(CURDIR)/.work/tmp' node --experimental-strip-types scripts/profile.mjs --producer-worker '$(abspath $(PRODUCER))' $(if $(SERVICE),--service '$(SERVICE)',) $(if $(WORKLOAD),--workload '$(abspath $(WORKLOAD))',) $(if $(DAILY),--daily '$(DAILY)',) $(foreach var,$(PRODUCER_VARS),--producer-var '$(var)') $(PROFILE_ARGS)

profile-test: work-ready node-ready worker-bundle observe-bundle
	cd cloudflare && TMPDIR='$(CURDIR)/.work/tmp' node scripts/run-tests.mjs --suite profile

integration-local: work-ready node-ready worker-bundle observe-bundle
	@set -eu; \
	shim='$(CURDIR)/.work/tmp/cf-shim'; \
	rm -rf "$$shim"; mkdir -p "$$shim"; \
	printf '#!/bin/sh\necho "cf $$*" >> "%s/calls"\nexit 99\n' "$$shim" > "$$shim/cf"; chmod +x "$$shim/cf"; \
	if [ "$$(uname -s)" = Darwin ]; then cp /bin/ps "$$shim/ps"; chmod 755 "$$shim/ps"; codesign --force --sign - "$$shim/ps"; fi; \
	cd cloudflare; \
	TMPDIR='$(CURDIR)/.work/tmp' node --experimental-strip-types --test test/scripts/offline.test.ts; \
	PATH="$$shim:$$PATH" TMPDIR='$(CURDIR)/.work/tmp' ../scripts/offline-run.sh node scripts/run-tests.mjs --suite local; \
	PATH="$$shim:$$PATH" TMPDIR='$(CURDIR)/.work/tmp' ../scripts/offline-run.sh node_modules/.bin/playwright test test/ui/local-stack.spec.ts --project desktop; \
	PATH="$$shim:$$PATH" TMPDIR='$(CURDIR)/.work/tmp' ../scripts/offline-run.sh node scripts/run-tests.mjs --file test/scripts/development.test.ts; \
	if [ -e "$$shim/calls" ]; then echo "cf was called:" >&2; cat "$$shim/calls" >&2; exit 1; fi; \
	echo "offline layers: app (the stack fails on any undeclared outbound request), os (the platform sandbox denies non-loopback network for tests and browser), credentials (CLOUDFLARE_* and CF_* removed, cf never called)"

integration-producer: work-ready node-ready worker-bundle observe-bundle
	cd cloudflare && TMPDIR='$(CURDIR)/.work/tmp' ../scripts/offline-run.sh node --experimental-strip-types --test test/producer/*.test.ts

agent-e2e: work-ready node-ready
	cd cloudflare && TMPDIR='$(CURDIR)/.work/tmp' pnpm run test:agent-e2e

node-deploy:
	@echo 'node-deploy is retired: the host Docker installation was removed; use make stats-deploy (native guest)' >&2; exit 1

node-e2e: work-ready node-ready
	cd cloudflare && TMPDIR='$(CURDIR)/.work/tmp' pnpm run test:node-e2e

release: agent-build

build-statsctl: work-ready node-ready
	@scripts/build-statsctl.sh
	@cp dist/statsctl-$$(grep '^version' agent/Cargo.toml | head -1 | sed -n 's/version = "\(.*\)"/\1/p').mjs dist/statsctl.mjs 2>/dev/null || true

publish-producer: work-ready node-ready
	mkdir -p '$(CURDIR)/.work/tmp/producer-pack'
	cd packages/producer && pnpm pack --pack-destination '$(CURDIR)/.work/tmp/producer-pack'
	$(STUFF) publish npm --tarball '$(CURDIR)'/.work/tmp/producer-pack/stats-producer-$$(jaq -r .version packages/producer/package.json).tgz

publish-producer-crate: work-ready
	$(STUFF) publish cargo -p stats-producer --registry mycrates

release-artifacts: work-ready node-ready
	@set -eu; \
	mkdir -p dist; \
	case "$$(uname -s)" in \
	  Darwin) agent/scripts/build-release.sh ;; \
	  Linux) agent/scripts/build-static.sh ;; \
	  *) echo "unsupported platform for agent release build" >&2; exit 1 ;; \
	esac; \
	$(MAKE) --no-print-directory build-statsctl; \
	cp install.sh dist/install.sh; \
	cp agent/dist/stats-* dist/ 2>/dev/null || true; \
	if [ -f agent/dist/SHA256SUMS ]; then cp agent/dist/SHA256SUMS dist/SHA256SUMS.agent; fi; \
	if [ -f dist/SHA256SUMS.statsctl ]; then :; fi; \
	cat dist/SHA256SUMS.agent dist/SHA256SUMS.statsctl > dist/SHA256SUMS 2>/dev/null || true; \
	ls -lh dist/

OFFLINE_SANDBOX_CHECK := $(if $(filter Darwin Linux,$(shell uname -s)),integration-local,)

# The dashboard goldens are macOS renders, so Linux CI runs test-ci and a
# macOS job runs the dashboard suite.
test-ci: fixtures agent-test cloudflare-test agent-e2e node-e2e smoke-local

test: test-ci dashboard-test $(OFFLINE_SANDBOX_CHECK)

check: fixtures agent-test release native-test cloudflare-test agent-e2e node-e2e smoke-local dashboard-test lint $(OFFLINE_SANDBOX_CHECK)

.PHONY: bench bench-check bench-list
bench:
	TMPDIR='$(CURDIR)/.work/tmp' node bench/run.mjs $(BENCH_ARGS)
bench-check:
	TMPDIR='$(CURDIR)/.work/tmp' node bench/run.mjs --check $(BENCH_ARGS)
bench-list:
	node bench/run.mjs --list

.PHONY: clean
clean:
	@if test -L ./agent; then printf '%s\n' 'make clean: ./agent must be a local directory' >&2; exit 1; fi
	@for artifact in ./agent/target ./agent/dist ./dist; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -d "$$artifact"; }; then \
	    printf '%s\n' "make clean: $$artifact must be a local build directory" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./agent/target ./agent/dist ./dist
