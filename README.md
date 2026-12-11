# Local DevSecOps & GitOps CI/CD Pipeline

A production-grade, fully local **DevSecOps & GitOps CI/CD pipeline** built with **FastAPI, Docker, Trivy, kind, Kustomize, and ArgoCD**.

The core security invariant is **strict shift-left enforcement**: unit tests, IaC/Dockerfile misconfiguration scanning (`trivy config`), and container image vulnerability scanning (`trivy image`) run **fail-fast** before any image is loaded into the Kubernetes cluster or any GitOps manifest change is committed and pushed to `main`.

---

## Architecture

```mermaid
flowchart LR
    Dev["Developer / Makefile Pipeline"] --> T1["Stage 1: pytest<br/>FastAPI Unit & /health Tests"]
    T1 --> B1["Stage 2: docker build<br/>Hardened Multi-Stage Image<br/>(Non-Root UID 10001)"]
    B1 --> S1["Stage 3a/b: trivy config<br/>Dockerfile & deploy/ IaC Gate<br/>(Fail on HIGH/CRITICAL)"]
    S1 --> S2["Stage 3c: trivy image<br/>Container CVE Gate<br/>(Fail on HIGH/CRITICAL)"]

    S1 -.->|Blocked on Finding| X1["Pipeline Aborted<br/>No Cluster Load / No Git Push"]
    S2 -.->|Blocked on CVE| X1

    S2 --> L1["Stage 4: kind load docker-image<br/>Immutable Git SHA Tag"]
    L1 --> K1["Stage 5: Kustomize Tag Update<br/>deploy/kustomization.yaml"]
    K1 --> G1["Stage 6: git push local-gitops main<br/>In-Cluster Git Smart HTTP Server"]

    subgraph KIND["kind Cluster (devsecops-gitops)"]
        GIT["git-server Namespace<br/>Git Smart HTTP Server<br/>(:30080 -> :80)"]
        ARGO["argocd Namespace<br/>ArgoCD Controller<br/>(Watches ONLY deploy/)"]
        APP["devsecops-app Namespace<br/>PSS: restricted<br/>FastAPI Deployment + Service"]

        G1 --> GIT
        ARGO -->|Pulls main:deploy/| GIT
        ARGO -->|Reconciles<br/>prune: true, selfHeal: true| APP
    end
```

### Security & GitOps Design Highlights
- **Strict Separation of Concerns**: ArgoCD watches **only** `deploy/`. ArgoCD CRDs (`argocd/`) and local cluster infrastructure (`infra/`) live outside `deploy/` so ArgoCD never self-manages its own control-plane definitions.
- **Least-Privilege ArgoCD `AppProject`**: [argocd/project.yaml](argocd/project.yaml) restricts the source repository URL, destination cluster/namespace (`devsecops-app`), and whitelisted Kubernetes resource kinds (`Namespace`, `Deployment`, `Service`).
- **Hardened Container Image**: [app/Dockerfile](app/Dockerfile) uses a multi-stage `python:3.13-alpine` build, upgrades OS packages, strips `pip`/`ensurepip` from runtime (eliminating bundled vendored CVEs), runs as non-root UID/GID `10001`, and includes a pure-Python `HEALTHCHECK`.
- **Kubernetes Pod Security (`restricted`)**: [deploy/namespace.yaml](deploy/namespace.yaml) enforces Pod Security Standards (`enforce: restricted`). [deploy/deployment.yaml](deploy/deployment.yaml) sets `runAsNonRoot: true`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`, `imagePullPolicy: IfNotPresent`, resource requests/limits, and HTTP `/health` probes.
- **Immutable Image Tags**: [deploy/kustomization.yaml](deploy/kustomization.yaml) pins the immutable Git short SHA tag (`images[].newTag`)—never `:latest`.
- **Isolated Cluster Context & Remote**: All `kubectl` calls explicitly target `--context kind-devsecops-gitops`, and local GitOps pushes target a dedicated `local-gitops` remote (`http://127.0.0.1:30080/devsecops-pipeline.git`) without modifying your `origin` remote.

---

## Repository Structure

```text
.
├── Makefile                    # Fail-fast CI/CD pipeline & cluster lifecycle targets
├── README.md                   # Architecture, setup, usage, and verification guide
├── app/
│   ├── main.py                 # Minimal FastAPI service (/health and /)
│   ├── requirements.txt        # Strictly pinned production dependencies
│   ├── Dockerfile              # Hardened, multi-stage, non-root container build
│   ├── .dockerignore
│   └── tests/
│       └── test_main.py        # FastAPI unit & healthcheck tests
├── deploy/                     # ONLY path watched by ArgoCD Application
│   ├── kustomization.yaml      # Declarative Kustomize config holding immutable image tag
│   ├── namespace.yaml          # Dedicated namespace (Pod Security Standard: restricted)
│   ├── deployment.yaml         # Hardened Deployment (probes, limits, non-root, IfNotPresent)
│   └── service.yaml            # ClusterIP Service
├── argocd/                     # Kept OUTSIDE deploy/ so ArgoCD does not self-manage CRDs
│   ├── project.yaml            # Scoped ArgoCD AppProject (RBAC & destination restrictions)
│   └── application.yaml        # Path-scoped ArgoCD Application (selfHeal: true, prune: true)
└── infra/                      # Local kind cluster config & in-cluster Git Smart HTTP server
    ├── kind-config.yaml
    ├── git-server.yaml
    └── git-server/
        ├── Dockerfile
        ├── entrypoint.sh
        └── httpd-git.conf
```

---

## Prerequisites

Ensure the following tools are installed and Docker Desktop is running:
- `git`
- `docker` (daemon running)
- `kind`
- `kubectl` (with built-in Kustomize support)
- `trivy`
- `make` (GNU Make; on Windows, Git Bash is used automatically by the `Makefile`)
- `python` / `python3`

---

## Quickstart & Setup

### 1. Bootstrap the Local Cluster, Git Server, and ArgoCD
```bash
make bootstrap
```
This runs:
1. `make kind-up` — Creates the `devsecops-gitops` `kind` cluster with localhost port mappings (`127.0.0.1:30080` for Git Smart HTTP, `127.0.0.1:30443` for optional ArgoCD UI).
2. `make git-server-up` — Builds and deploys the lightweight in-cluster Git Smart HTTP server (`git-server` namespace) and configures the `local-gitops` Git remote.
3. `make argocd-install` — Installs ArgoCD into the `argocd` namespace and waits for all core components to become Ready.
4. `make argocd-bootstrap` — Applies `argocd/project.yaml` and `argocd/application.yaml`.

### 2. Run the Fail-Fast DevSecOps CI/CD Pipeline
```bash
make pipeline
```
Executes every stage strictly in order (aborting immediately on any failure):
1. `make test` — Runs FastAPI unit tests (`pytest`).
2. `make build` — Builds `local/devsecops-fastapi:<git-sha>`.
3. `make scan` — Runs `trivy config` on `app/` & `deploy/` and `trivy image` on the built image (`--severity HIGH,CRITICAL --exit-code 1`).
4. `make load-image` — Loads the verified image into `kind` (`kind load docker-image`).
5. `make update-tag` — Updates `newTag` in `deploy/kustomization.yaml` and validates `kubectl kustomize deploy`.
6. `make deploy-gitops` — Commits `deploy/kustomization.yaml` and pushes `main` to `local-gitops`, triggering ArgoCD reconciliation.

### 3. Verify Deployment & Live Healthcheck
```bash
make verify
```
Checks ArgoCD `Sync` and `Health` status, verifies rollout and pods in `devsecops-app`, confirms the running container UID is `10001` (non-root), and queries `GET /health`.

---

## Security & GitOps Verification Drills

### 1. Test Shift-Left IaC/Dockerfile Blocking
Temporarily set `privileged: true` in `deploy/deployment.yaml` or `USER root` in `app/Dockerfile`, then run:
```bash
make scan-config
```
Expected: Trivy exits non-zero (`exit code 1`) and aborts `make pipeline` before any image load or Git push.

### 2. Test Shift-Left Vulnerable Image Blocking
Test Trivy against a known vulnerable image:
```bash
make scan-image FULL_IMAGE=python:3.9.0-slim
```
Expected: Trivy reports `HIGH`/`CRITICAL` CVEs and fails fast (`exit code 1`).

### 3. Test ArgoCD Self-Heal Drift Remediation
Manually mutate the live replica count in `kind`:
```bash
kubectl --context kind-devsecops-gitops -n devsecops-app scale deployment devsecops-fastapi --replicas=1
```
Within seconds, ArgoCD detects drift from `main` (`replicas: 2`) and automatically reconciles the Deployment back to 2 replicas (`selfHeal: true`).

---

## Teardown
```bash
make kind-down
```
