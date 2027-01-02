.DEFAULT_GOAL := check

STATS_DOMAIN ?= stats.17166969.xyz
STATS_URL ?= https://$(STATS_DOMAIN)
SECRETS_FILE ?=
SSH ?= local
STUFF ?= stuff
NATIVE_DEPLOY ?= deploy/native/deploy.sh
export STATS_DOMAIN
export STATS_URL

.PHONY: test-ci work-ready node-ready fixtures fixtures-write node-e2e agent-test agent-build agent-build-macos add-host add-host-check cloudflare-test dashboard-test lint stats-deploy stats-deploy-check stats-rollback deploy deploy-hosts push-hosts smoke-deployed release release-artifacts build-statsctl publish-producer publish-producer-crate test check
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

.PHONY: native-test
native-test: work-ready node-ready
	TMPDIR='$(CURDIR)/.work/tmp' node --experimental-strip-types --test $(wildcard deploy/native/*.test.mts)

fixtures: node-ready
	node scripts/check-fixtures.mjs

fixtures-write: work-ready node-ready
	cd agent && STATS_WRITE_FIXTURES=1 TMPDIR='$(CURDIR)/.work/tmp' cargo test --test conformance the_encoder_reproduces_every_golden_frame_from_its_semantic_source
	cd cloudflare && STATS_WRITE_FIXTURES=1 node --experimental-strip-types --test test/ingest/acks.test.ts
	node scripts/check-fixtures.mjs

agent-test: work-ready
	cd agent && TMPDIR='$(CURDIR)/.work/tmp' cargo test --all-targets

agent-build: work-ready
	TMPDIR='$(CURDIR)/.work/tmp' agent/scripts/build-static.sh $(AGENT_ARCH)

agent-build-macos: work-ready
	cd agent && TMPDIR='$(CURDIR)/.work/tmp' cargo build --release

add-host-check:
	@test -n '$(NAME)' || { echo 'usage: make add-host NAME=<label> [SSH=<user@host>|local] [PROFILE=<persistent|economical|ephemeral>]' >&2; exit 2; }

add-host: add-host-check
	@set -eu; \
	if [ '$(SSH)' = local ]; then system=$$(uname -sm); else \
	  system=$$(ssh $${SSH_OPTS:--o BatchMode=yes -o ConnectTimeout=10} -- '$(SSH)' uname -sm); \
	fi; \
	case "$$system" in \
	  'Darwin '*) set -- agent-build-macos ;; \
	  'Linux x86_64'|'Linux aarch64') set -- agent-build AGENT_ARCH="$${system#Linux }" ;; \
	  *) echo "add-host: $(SSH) reported '$$system'; expected macOS, or Linux on x86_64 or aarch64" >&2; exit 1 ;; \
	esac; \
	$(MAKE) --no-print-directory "$$@"; \
	deploy/add-host.sh '$(NAME)' '$(SSH)' '$(PROFILE)'

cloudflare-test: work-ready node-ready
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry typecheck
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry test

dashboard-test: work-ready
	@test -z "$$(git ls-files '*.png')" || { echo 'PNG files must not be tracked; use webp' >&2; git ls-files '*.png' >&2; exit 1; }
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry build
	TMPDIR='$(CURDIR)/.work/tmp' pnpm --filter @stats/telemetry test:ui

lint: node-ready
	pnpm --filter @stats/telemetry lint

stats-deploy-check: work-ready node-ready
	$(NATIVE_DEPLOY) --check

stats-deploy: work-ready node-ready
	$(NATIVE_DEPLOY)

stats-rollback: work-ready node-ready
	$(NATIVE_DEPLOY) --rollback $(RELEASE)

deploy: work-ready node-ready
	@$(MAKE) --no-print-directory stats-deploy-check
	@scripts/step.sh 'fixtures' $(MAKE) --no-print-directory fixtures
	@scripts/step.sh 'receiver tests' $(MAKE) --no-print-directory cloudflare-test
	@scripts/step.sh 'dashboard tests' $(MAKE) --no-print-directory dashboard-test
	@scripts/step.sh 'agent tests' $(MAKE) --no-print-directory agent-test
	@scripts/step.sh 'agent build' $(MAKE) --no-print-directory agent-build
	@$(MAKE) --no-print-directory stats-deploy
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

.PHONY: observer-deploy recovery-deploy
observer-deploy:
	deploy/observer/deploy.sh

recovery-deploy:
	deploy/native/recovery-deploy.sh

smoke-deployed:
	STATS_URL='$(STATS_URL)' deploy/deployed-smoke.sh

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

# The dashboard goldens are macOS renders, so Linux CI runs test-ci and a
# macOS job runs the dashboard suite.
test-ci: fixtures agent-test cloudflare-test node-e2e

test: test-ci dashboard-test

check: fixtures agent-test release native-test cloudflare-test node-e2e dashboard-test lint

.PHONY: clean
clean:
	@if test -L ./agent; then printf '%s\n' 'make clean: ./agent must be a local directory' >&2; exit 1; fi
	@for artifact in ./agent/target ./agent/dist ./dist; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -d "$$artifact"; }; then \
	    printf '%s\n' "make clean: $$artifact must be a local build directory" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./agent/target ./agent/dist ./dist
