SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

.PHONY: help ci preflight cluster infra argocd images bump-image bootstrap demo \
        deploy-dev promote-stage prod-gate approve-prod test-selfheal test-rbac \
        audit verify teardown all

help: ## list targets
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
	  | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'

ci: ## static checks: syntax, tests, lint, manifest validation, guardrail invariants
	@bash scripts/96-ci.sh

preflight: ## check tools, docker, ports; record what was found
	@bash scripts/00-preflight.sh

cluster: ## create the kind cluster and the local registry (idempotent)
	@bash scripts/10-cluster.sh

infra: ## build/run git-server and mock-slack, seed the GitOps repository
	@bash scripts/15-infra.sh

argocd: ## install Argo CD, provision the demo accounts and RBAC
	@bash scripts/20-argocd.sh

images: ## build, tag and push the application image (version from conventional commits)
	@bash scripts/30-images.sh

bump-image: ## build the next patch version instead of the derived one
	@BUMP=patch bash scripts/30-images.sh

bootstrap: ## apply the app of apps; dev+stage converge, prod is held
	@bash scripts/40-bootstrap.sh

deploy-dev: ## commit the image tag for dev and wait for Argo CD
	@bash scripts/50-deploy-dev.sh

promote-stage: ## commit the same artifact to stage
	@bash scripts/60-promote-stage.sh

prod-gate: ## commit the prod change, prove it is not applied, prove dev is denied
	@bash scripts/70-prod-gate.sh

approve-prod: ## approve production as the sre account (records the approval)
	@bash scripts/75-approve-prod.sh

test-selfheal: ## prove a manual kubectl change is reverted by self-heal
	@bash scripts/80-test-selfheal.sh

test-rbac: ## prove the read-only kubeconfig and the dev/prod RBAC split
	@bash scripts/82-test-rbac.sh

audit: ## render the consolidated audit trail
	@bash scripts/90-audit.sh

verify: ## assert the end state of the whole pipeline
	@bash scripts/95-verify.sh

demo: ## the full story end to end, ending with the audit trail
	@bash scripts/97-demo.sh

teardown: ## delete the cluster and stop the registry (keeps evidence)
	@bash scripts/99-teardown.sh

all: ci cluster infra argocd images bootstrap demo ## ci then the full demo
