ROOT_DIR:=$(shell dirname $(realpath $(lastword $(MAKEFILE_LIST))))

.PHONY: all compile docker-compile local-compile \
        test test-locked docker-test docker-test-locked \
        local-test local-eunit local-dialyzer local-clean \
        docs docker-docs local-docs \
        dialyzer docker-dialyzer shell docker-shell local-shell \
        lint-secrets lint-secrets-history lint-secrets-tree lint-secrets-staged \
        lint-rebar3-attestation lint-rebar3-pin \
        docker-build docker-build-locked prepare-build \
        resolve-checkouts dev-upgrade clean

REBAR3 ?= rebar3
export HOST_UID ?= $(shell id -u)
export HOST_GID ?= $(shell id -g)
CHECKOUTS_OVERRIDE = docker-compose.checkouts.yml
LOCKED_OVERRIDE = docker-compose.locked.yml
CHECKOUTS_DIR ?=
COMPOSE_BASE ?= docker compose -f docker-compose.test.yml
COMPOSE_DEV = $(COMPOSE_BASE) -f $(CHECKOUTS_OVERRIDE)
COMPOSE_LOCKED = $(COMPOSE_BASE) -f $(LOCKED_OVERRIDE)
GITLEAKS_IMAGE ?= ghcr.io/gitleaks/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f
GITLEAKS_SOURCE ?= .
GITLEAKS_FLAGS ?=
GITLEAKS_TREE_FLAGS ?=
export REBAR3_VERSION ?= 3.28.0
REBAR3_URL = https://github.com/erlang/rebar3/releases/download/$(REBAR3_VERSION)/rebar3

export BUILDX_BUILDER ?= default

all: compile

compile: docker-compile
test: docker-test
test-locked: docker-test-locked
docs: docker-docs
dialyzer: docker-dialyzer
shell: docker-shell

resolve-checkouts:
	@sh scripts/resolve-checkouts "$(CHECKOUTS_DIR)" > $(CHECKOUTS_OVERRIDE)

prepare-build:
	@mkdir -p _build
	@if [ ! -w _build ]; then \
		echo "ERROR: _build is not writable by $$(id -un)." >&2; \
		echo "Clear the root-owned directory and stale build volume, then re-run." >&2; \
		exit 1; \
	fi

docker-build: resolve-checkouts prepare-build
	$(COMPOSE_DEV) build

docker-build-locked: prepare-build
	$(COMPOSE_BASE) build

docker-compile: docker-build
	$(COMPOSE_DEV) run --rm test make local-compile

docker-test: docker-build
	$(COMPOSE_DEV) run --rm test

docker-test-locked: LOCKED_COMMAND := make local-test
docker-docs: LOCKED_COMMAND := make local-docs
docker-test-locked docker-docs: prepare-build
	@set -eu; \
	sh scripts/verify-erlang-lock; \
	work="$$(mktemp -d "$${TMPDIR:-/tmp}/lachesis-locked-XXXXXXXX")"; \
	project="$$(basename "$$work" | tr '[:upper:]' '[:lower:]')"; \
	export LACHESIS_LOCK_ACCESS=ro; \
	trap 'status=$$?; $(COMPOSE_LOCKED) -p "$$project" down --volumes --rmi local || status=1; rmdir "$$work" || status=1; exit $$status' EXIT; \
	$(COMPOSE_LOCKED) -p "$$project" run --rm --build test $(LOCKED_COMMAND)

docker-dialyzer: docker-build
	$(COMPOSE_DEV) run --rm test make local-dialyzer

docker-shell: docker-build
	$(COMPOSE_DEV) run --rm test make local-shell

local-compile:
	$(REBAR3) compile

local-test: local-clean local-eunit local-dialyzer
	$(REBAR3) cover

local-clean:
	$(REBAR3) clean
	$(REBAR3) as test clean
	rm -rf _build/default/lib/lachesis _build/test/lib/lachesis

local-eunit:
	$(REBAR3) eunit

local-dialyzer:
	$(REBAR3) dialyzer

local-docs:
	$(REBAR3) ex_doc

local-shell:
	$(REBAR3) shell

lint-secrets: lint-secrets-history lint-secrets-tree

lint-secrets-history:
	docker run --rm \
		--user "$$(id -u):$$(id -g)" \
		--network none \
		--read-only \
		--cap-drop=ALL \
		--tmpfs /tmp:rw,noexec,nosuid,size=16m \
		-v "$(ROOT_DIR):/repo:ro" \
		-w /repo \
		$(GITLEAKS_IMAGE) git $(GITLEAKS_SOURCE) $(GITLEAKS_FLAGS) --redact --no-banner --verbose

lint-secrets-tree:
	docker run --rm \
		--user "$$(id -u):$$(id -g)" \
		--network none \
		--read-only \
		--cap-drop=ALL \
		--tmpfs /tmp:rw,noexec,nosuid,size=16m \
		-v "$(ROOT_DIR):/repo:ro" \
		-w /repo \
		$(GITLEAKS_IMAGE) dir $(GITLEAKS_SOURCE) $(GITLEAKS_TREE_FLAGS) --redact --no-banner --verbose

lint-secrets-staged: GITLEAKS_FLAGS := --pre-commit --staged
lint-secrets-staged: lint-secrets-history

lint-rebar3-pin:
	@set -eu; \
	pinned_version="$$(sed -n 's/^ARG REBAR3_VERSION=//p' Dockerfile.test)"; \
	pinned_sha256="$$(sed -n 's/^ARG REBAR3_SHA256=//p' Dockerfile.test)"; \
	attested_sha256="$${ATTESTED_REBAR3_SHA256:-}"; \
	if [ "$$pinned_version" != "$$REBAR3_VERSION" ] || \
		! printf '%s\n' "$$attested_sha256" | grep -Eq '^[0-9a-f]{64}$$' || \
		[ "$$pinned_sha256" != "$$attested_sha256" ]; then \
		echo "ERROR: Dockerfile.test rebar3 pin differs from the attested release." >&2; \
		exit 1; \
	fi; \
	printf 'Verified Dockerfile.test rebar3 %s (%s)\n' "$$pinned_version" "$$pinned_sha256"

lint-rebar3-attestation:
	@set -e; \
	tmp="$$(mktemp -d)"; \
	trap 'rm -rf "$$tmp"' EXIT; \
	curl -fsSL "$(REBAR3_URL)" -o "$$tmp/rebar3"; \
	gh attestation verify "$$tmp/rebar3" \
		--repo erlang/rebar3 \
		--signer-workflow erlang/rebar3/.github/workflows/publish.yml \
		--deny-self-hosted-runners; \
	digest="$$(sha256sum "$$tmp/rebar3")"; \
	$(MAKE) lint-rebar3-pin ATTESTED_REBAR3_SHA256="$${digest%% *}"

dev-upgrade: prepare-build
	@sh scripts/verify-erlang-lock --snapshot > _build/rebar-lock.before
	@target='$(DEP)'; \
	if [ -z "$$target" ]; then \
		echo "Bumping all git deps to latest allowed refs..."; \
		unlock_cmd='rebar3 unlock --all'; \
		rm_cmd='rm -rf _build/default/lib _build/test/lib'; \
	else \
		echo "Bumping $$target..."; \
		unlock_cmd="rebar3 unlock $$target"; \
		rm_cmd="rm -rf _build/default/lib/$$target _build/test/lib/$$target"; \
	fi; \
	LACHESIS_LOCK_ACCESS=rw $(COMPOSE_LOCKED) run --rm test sh -c "$$unlock_cmd && $$rm_cmd && rebar3 deps && rebar3 lock"
	@rc=0; sh scripts/verify-erlang-lock --since _build/rebar-lock.before $(DEP) || rc=$$?; \
		rm -f _build/rebar-lock.before; \
		exit $$rc

clean:
	rm -rf _build $(CHECKOUTS_OVERRIDE)
