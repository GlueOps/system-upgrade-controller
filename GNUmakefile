# GlueOps fork entry points. GNU make reads GNUmakefile instead of Makefile, so
# upstream's Makefile stays untouched and merges cleanly. See AGENTS.md.
include Makefile

# The upstream release main is based on. Bump it when resyncing.
UPSTREAM_TAG := v0.21.1
FORK_IMAGE := ghcr.io/glueops/system-upgrade-controller
FORK_SOURCE := https://github.com/GlueOps/system-upgrade-controller
FORK_TAG ?= dev
FORK_LABEL := --label org.opencontainers.image.source=$(FORK_SOURCE)
# one pin for golangci-lint: the version upstream's CI installs
GOLANGCI_LINT_VERSION := $(shell sed -n 's/^GOLANGCI_LINT_VERSION="\(.*\)"/\1/p' scripts/install-ci-tools)

export UPSTREAM_TAG FORK_IMAGE FORK_LABEL

.PHONY: fork-image
fork-image: ## build the controller image for this machine's architecture
	@$(MAKE) --no-print-directory buildx \
		BUILDX_TARGET=controller \
		BUILDX_TAG_ARGS="--tag $(FORK_IMAGE):$(FORK_TAG)" \
		BUILDX_EXTRA_ARGS="--load --provenance=false $(FORK_LABEL)"
	@echo "Built $(FORK_IMAGE):$(FORK_TAG)"

.PHONY: fork-unit
fork-unit: ## unit tests, in a container
	@$(MAKE) --no-print-directory buildx \
		BUILDX_TARGET=unit-test \
		BUILDX_OUTPUT=type=cacheonly \
		BUILDX_EXTRA_ARGS="--progress=plain"

.PHONY: fork-lint
fork-lint: ## golangci-lint and go fmt, in a container
	@$(MAKE) --no-print-directory buildx \
		BUILDX_TARGET=validate \
		BUILDX_OUTPUT=type=cacheonly \
		BUILDX_EXTRA_ARGS="--progress=plain --build-arg GOLANGCI_LINT_VERSION=$(GOLANGCI_LINT_VERSION)"

.PHONY: fork-chart-check
fork-chart-check: ## lint the chart, compare its default render with upstream's manifests, test its values
	@./scripts/chart check

.PHONY: fork-os-patch-test
fork-os-patch-test: ## shellcheck and test the OS patching scripts, with stubs, in the images they run in
	@./scripts/os-patch-test

.PHONY: fork-check
fork-check: ## lint, unit tests, the chart and script checks and the image build, concurrently
	@$(MAKE) --no-print-directory -j5 --output-sync=target fork-lint fork-unit fork-chart-check fork-os-patch-test fork-image

.PHONY: fork-chart
fork-chart: ## package the chart for release $(TAG) into dist/chart/
	@./scripts/chart package "$(TAG)"

.PHONY: fork-push-chart
fork-push-chart: ## CI only: package the chart for release $(TAG) and push it to GHCR
	@./scripts/chart push "$(TAG)"

.PHONY: fork-pull-chart
fork-pull-chart: ## pull the published chart for release $(TAG) anonymously and check its version
	@./scripts/chart pull "$(TAG)"

.PHONY: fork-push-image
fork-push-image: ## CI only: build linux/amd64+arm64 and push $(FORK_IMAGE):$(TAG)
	@test -n "$(TAG)" || { echo "TAG is required" >&2; exit 2; }
	@$(MAKE) --no-print-directory push-image \
		REPO=ghcr.io/glueops TAG=$(TAG) DRONE_TAG=$(TAG) \
		TARGET_PLATFORMS=linux/amd64,linux/arm64 \
		BUILDX_ARGS="--provenance=false --sbom=false $(FORK_LABEL)"

.PHONY: e2e-k3d
e2e-k3d: ## e2e on throwaway k3d clusters: PARALLEL=<n> KEEP=1 CASE=<worker> FOCUS=<regex>
	@./scripts/e2e-k3d run

.PHONY: e2e-k3d-regression
e2e-k3d-regression: ## prove the per-node gate test fails on unmodified upstream $(UPSTREAM_TAG)
	@CASE=regression ./scripts/e2e-k3d run

.PHONY: e2e-k3d-clean
e2e-k3d-clean: ## delete every e2e cluster, test container and image left behind by any run
	@./scripts/e2e-k3d clean
