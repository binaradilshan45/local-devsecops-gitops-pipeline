# Local DevSecOps & GitOps CI/CD Pipeline Makefile
# Enforces strict fail-fast shift-left security gates before any cluster load or GitOps push.

ifeq ($(OS),Windows_NT)
  SHELL := C:/PROGRA~1/Git/bin/bash.exe
  PYTHON := python
  VENV_PYTHON := .venv/Scripts/python.exe
else
  SHELL := /usr/bin/env bash
  PYTHON := python3
  VENV_PYTHON := .venv/bin/python
endif

.SHELLFLAGS := -euo pipefail -c

CLUSTER_NAME      ?= devsecops-gitops
KUBECTL           := kubectl --context kind-$(CLUSTER_NAME)
APP_NAME          ?= devsecops-fastapi
APP_NAMESPACE     ?= devsecops-app
IMAGE_NAME        ?= local/$(APP_NAME)
GIT_SHA           := $(shell git rev-parse --short HEAD 2>/dev/null || echo "0.1.0")
IMAGE_TAG         ?= $(GIT_SHA)
FULL_IMAGE        := $(IMAGE_NAME):$(IMAGE_TAG)

GIT_SERVER_IMAGE  ?= local/git-http-server:1.0.0
GIT_REMOTE        ?= local-gitops
GIT_REMOTE_URL    ?= http://127.0.0.1:30080/devsecops-pipeline.git
ARGOCD_VERSION    ?= stable
TRIVY_SEVERITY    ?= HIGH,CRITICAL

.PHONY: help venv test build scan-config scan-image scan \
        kind-up kind-down git-server-up argocd-install argocd-bootstrap bootstrap \
        load-image update-tag deploy-gitops pipeline verify clean

help: ## Show available targets
	@echo "Local DevSecOps & GitOps Pipeline Targets:"
	@grep -E '^[a-zA-Z0-9_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

venv: ## Create local Python virtual environment with app and test dependencies
	@if [ ! -f "$(VENV_PYTHON)" ]; then \
		$(PYTHON) -m venv .venv; \
	fi
	@$(VENV_PYTHON) -m pip install --quiet -r app/requirements.txt pytest==9.2.0 httpx==0.29.0

test: venv ## Run FastAPI unit and healthcheck tests
	@echo "==> [STAGE 1] Running FastAPI unit tests..."
	@PYTHONPATH=app $(VENV_PYTHON) -m pytest -v app/tests

build: ## Build hardened Docker image with immutable tag
	@echo "==> [STAGE 2] Building container image $(FULL_IMAGE)..."
	@docker build \
		--build-arg APP_VERSION=$(IMAGE_TAG) \
		-t $(FULL_IMAGE) \
		-f app/Dockerfile \
		app

scan-config: ## Shift-left IaC & Dockerfile misconfiguration scan (fails on HIGH/CRITICAL)
	@echo "==> [STAGE 3a] Scanning Dockerfile with Trivy..."
	@trivy config --severity $(TRIVY_SEVERITY) --exit-code 1 app/
	@echo "==> [STAGE 3b] Scanning Kubernetes manifests (deploy/) with Trivy..."
	@trivy config --severity $(TRIVY_SEVERITY) --exit-code 1 deploy/

scan-image: ## Shift-left container image CVE scan (fails on HIGH/CRITICAL)
	@echo "==> [STAGE 3c] Scanning container image $(FULL_IMAGE) with Trivy..."
	@trivy image --severity $(TRIVY_SEVERITY) --exit-code 1 $(FULL_IMAGE)

scan: scan-config scan-image ## Run all shift-left Trivy security gates
	@echo "==> All shift-left Trivy security gates PASSED."

kind-up: ## Create local kind cluster with port mappings
	@echo "==> Bootstrapping kind cluster '$(CLUSTER_NAME)'..."
	@if kind get clusters | grep -qx "$(CLUSTER_NAME)"; then \
		echo "kind cluster '$(CLUSTER_NAME)' already exists."; \
	else \
		kind create cluster --config infra/kind-config.yaml; \
	fi
	@$(KUBECTL) cluster-info

kind-down: ## Destroy local kind cluster
	@echo "==> Deleting kind cluster '$(CLUSTER_NAME)'..."
	@kind delete cluster --name $(CLUSTER_NAME)

git-server-up: ## Build and deploy in-cluster local Git Smart HTTP server
	@echo "==> Deploying local Git HTTP server inside kind..."
	@docker build -t $(GIT_SERVER_IMAGE) infra/git-server
	@kind load docker-image $(GIT_SERVER_IMAGE) --name $(CLUSTER_NAME)
	@$(KUBECTL) apply -f infra/git-server.yaml
	@$(KUBECTL) -n git-server rollout status deployment/git-server --timeout=120s
	@if git remote get-url $(GIT_REMOTE) >/dev/null 2>&1; then \
		git remote set-url $(GIT_REMOTE) $(GIT_REMOTE_URL); \
	else \
		git remote add $(GIT_REMOTE) $(GIT_REMOTE_URL); \
	fi
	@echo "==> Git remote '$(GIT_REMOTE)' configured -> $(GIT_REMOTE_URL)"

argocd-install: ## Install ArgoCD into the kind cluster
	@echo "==> Installing ArgoCD ($(ARGOCD_VERSION))..."
	@$(KUBECTL) create namespace argocd --dry-run=client -o yaml | $(KUBECTL) apply -f -
	@$(KUBECTL) apply --server-side --force-conflicts -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/$(ARGOCD_VERSION)/manifests/install.yaml
	@echo "==> Waiting for ArgoCD core workloads to become Ready..."
	@$(KUBECTL) -n argocd rollout status deployment/argocd-redis --timeout=600s
	@$(KUBECTL) -n argocd rollout status deployment/argocd-server --timeout=600s
	@$(KUBECTL) -n argocd rollout status deployment/argocd-repo-server --timeout=600s
	@$(KUBECTL) -n argocd rollout status deployment/argocd-applicationset-controller --timeout=600s
	@$(KUBECTL) -n argocd rollout status statefulset/argocd-application-controller --timeout=600s

argocd-bootstrap: ## Apply scoped ArgoCD AppProject and Application manifests
	@echo "==> Applying ArgoCD AppProject and Application..."
	@$(KUBECTL) apply -f argocd/project.yaml
	@$(KUBECTL) apply -f argocd/application.yaml

bootstrap: kind-up git-server-up argocd-install argocd-bootstrap ## Full cluster, local Git server, and ArgoCD bootstrap
	@echo "==> Cluster bootstrap complete."

load-image: ## Load verified container image into the kind cluster
	@echo "==> [STAGE 4] Loading verified image $(FULL_IMAGE) into kind..."
	@kind load docker-image $(FULL_IMAGE) --name $(CLUSTER_NAME)

update-tag: ## Update immutable image tag in deploy/kustomization.yaml and validate Kustomize
	@echo "==> [STAGE 5] Updating deploy/kustomization.yaml newTag -> $(IMAGE_TAG)..."
	@$(PYTHON) -c "import pathlib, re; p = pathlib.Path('deploy/kustomization.yaml'); s = p.read_text(); s2, n = re.subn(r'(newTag:\s*)\"[^\"]+\"', r'\1\"$(IMAGE_TAG)\"', s); assert n == 1, 'newTag pattern not found'; p.write_text(s2)"
	@kubectl kustomize deploy >/dev/null
	@echo "==> Kustomize manifest render validated."

deploy-gitops: ## Commit deploy/kustomization.yaml update and push main to trigger ArgoCD sync
	@echo "==> [STAGE 6] Pushing GitOps state to $(GIT_REMOTE)/main..."
	@if ! git diff --quiet deploy/kustomization.yaml; then \
		git add deploy/kustomization.yaml; \
		git commit -m "chore(gitops): update $(APP_NAME) image tag to $(IMAGE_TAG)"; \
	else \
		echo "deploy/kustomization.yaml already at tag $(IMAGE_TAG)."; \
	fi
	@git push $(GIT_REMOTE) main
	@echo "==> GitOps push complete. ArgoCD will reconcile deploy/."

pipeline: test build scan load-image update-tag deploy-gitops ## Full fail-fast DevSecOps CI/CD pipeline
	@echo "==> PIPELINE SUCCEEDED for $(FULL_IMAGE)"

verify: ## Verify ArgoCD sync/health, pod security context, and live /health endpoint
	@echo "==> Checking ArgoCD Application status..."
	@$(KUBECTL) -n argocd get application $(APP_NAME) -o jsonpath='Sync={.status.sync.status} Health={.status.health.status} Revision={.status.sync.revision}{"\n"}'
	@echo "==> Checking Deployment rollout and Pods in $(APP_NAMESPACE)..."
	@$(KUBECTL) -n $(APP_NAMESPACE) rollout status deployment/$(APP_NAME) --timeout=120s
	@$(KUBECTL) -n $(APP_NAMESPACE) get pods -o wide
	@echo "==> Verifying non-root UID & /health endpoint from inside cluster..."
	@POD=$$($(KUBECTL) -n $(APP_NAMESPACE) get pods -l app.kubernetes.io/name=$(APP_NAME) -o jsonpath='{.items[0].metadata.name}'); \
	$(KUBECTL) -n $(APP_NAMESPACE) exec $$POD -- id; \
	$(KUBECTL) -n $(APP_NAMESPACE) exec $$POD -- python -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=3).read().decode())"

clean: ## Remove local Python caches
	@rm -rf .pytest_cache app/__pycache__ app/tests/__pycache__
