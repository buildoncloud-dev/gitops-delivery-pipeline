# gitops-delivery-pipeline

Multi-environment delivery where **git is the only interface to the cluster**:
Argo CD reconciles dev, stage and production from one repository, images are
tagged from conventional commits, and production moves only when a human says so.
Every step leaves evidence — sync revision, actor, digest, notification.

Runs entirely on one machine: a kind cluster, a local OCI registry, a local git
daemon and a mock Slack receiver. No cloud account, no GitHub access, no
credentials.

```bash
make ci     # static checks: tests, lint, manifest validation, guardrail invariants
make demo   # the whole story, end to end, ending with the audit trail
```

Ports 5051/8080/8081 are defaults. `make preflight` probes them, records whatever
it actually chose in `artifacts/ports.env`, and every later script adopts that
choice -- so a busy port changes one number instead of failing the run. After a
run, `artifacts/ports.env` tells you where Argo CD and the mock receiver are.

`gitops/envs/*.yaml` in this repository is the **seed** for the GitOps
repository: after `make infra` seeds `artifacts/git-server/gitops.git`, that
repository owns its history and the automation commits to it. Editing the seed
files later does not retroactively change a seeded repository.

---

## Architecture

```
 developer / CI                        this machine
┌──────────────────┐          ┌──────────────────────────────────────────────────┐
│ app repository   │          │ kind cluster "gitops-delivery"                   │
│  app/            │  build   │                                                  │
│  .github/        │─────────▶│  registry (localhost:5051) ◀── push/pull         │
└────────┬─────────┘  push    │      ▲                                           │
         │                    │      │ image                                        │
         │ bump image tag     │  ┌───┴──────────┐   git://    ┌─────────────────┐  │
         ▼                    │  │ Argo CD      │◀────────────│ git-daemon      │  │
┌──────────────────┐  push    │  │ repo-server  │             │ (bare repos)    │  │
│ GitOps repo      │─────────▶│  └───┬──────────┘             └────────▲────────┘  │
│  bootstrap/      │  git://  │      │ reconcile                      │ bind mount│
│   AppProjects    │          │      ▼                                │           │
│   ApplicationSets│          │  ┌────────────┬────────────┬──────────┴────────┐  │
│  charts/         │          │  │ delivery-  │ delivery-  │ delivery-prod     │  │
│  envs/{dev,      │          │  │ dev        │ stage      │ (manual sync)     │  │
│       stage,prod}│          │  └─────┬──────┴─────┬──────┴──────────┬────────┘  │
└──────────────────┘          │        │            │                 │           │
                              │        └────────────┴─────────────────┘           │
                              │             notifications │                       │
                              │                    ┌──────▼───────┐               │
                              │                    │ mock-slack   │──▶ events.jsonl│
                              │                    └──────────────┘               │
                              └──────────────────────────────────────────────────┘
                                    host bind mounts: artifacts/git-server, artifacts/slack
```

Three independent guardrails separate production from everything else:

| Guardrail | Where it is enforced | How it is proven |
|---|---|---|
| No automated sync | `appset-prod.yaml` has no `syncPolicy.automated` | `40-bootstrap.sh` asserts prod stays `OutOfSync` |
| Deny sync window | `project-prod.yaml` `syncWindows` (manual sync still allowed) | Argo CD evaluates it on every sync |
| RBAC | `argocd/values.yaml` → `policy.csv` | `82-test-rbac.sh` asks the API server; `70-prod-gate.sh` attempts a real sync as `dev` and is denied |

A fourth guardrail covers runtime drift: dev has `selfHeal: true`, and
`80-test-selfheal.sh` scales the deployment with `kubectl` and proves Argo CD
puts it back.

---

## What `make demo` actually does

| Phase | Script | What it shows |
|---|---|---|
| 1 | `00-preflight.sh` | tool, daemon and port checks, recorded |
| 2 | `10-cluster.sh` | local registry + kind cluster wired via containerd |
| 3 | `15-infra.sh` | mock Slack, git-daemon, seeded bare GitOps repository |
| 4 | `20-argocd.sh` | Argo CD install, `dev`/`sre` accounts, RBAC, read-only kubeconfig RBAC |
| 5 | `30-images.sh` | version derived from conventional commits → build → tag → push |
| 6 | `40-bootstrap.sh` | app-of-apps applied; dev+stage converge; **prod held** |
| 7 | `75-approve-prod.sh` | SRE approves the baseline production deployment |
| 8 | `30-images.sh` (`BUMP=patch`) | a second release enters the pipeline |
| 9 | `50-deploy-dev.sh` | dev moves because a commit moved, not because of kubectl |
| 10 | `60-promote-stage.sh` | the same artifact is promoted to stage |
| 11 | `70-prod-gate.sh` | prod change committed → not applied → developer sync denied |
| 12 | `75-approve-prod.sh` | SRE approval → prod deployed, revision + actor recorded |
| 13 | `80-test-selfheal.sh` | manual `kubectl scale` is reverted |
| 14 | `82-test-rbac.sh` | read-only kubeconfig and the dev/prod RBAC split |
| 15 | `90-audit.sh` | consolidated audit trail |
| 16 | `95-verify.sh` | end-state assertions |

Each script is independently runnable through its `make` target; `make demo`
only sequences them.

---

## Observed results on this machine

Recorded by `make demo` (Windows 11, Docker Desktop, kind v1.30, Argo CD v3.6.1,
chart 10.18.0). Full transcript: `reports/demo-final.log`.

| Phase | Observed |
|---|---|
| whole run | 12 phases, **183 s**, exit 0 |
| cluster | kind `gitops-delivery` (v1.31.4), registry `localhost:5051` |
| Argo CD | installed, `dev` + `sre` accounts authenticated, read-only RBAC published |
| release 1 | version `0.1.3` derived from tags, image pushed, digest recorded |
| bootstrap | root Synced, three Applications generated, dev+stage auto-synced |
| prod invariant | no automated sync policy, **0 automated syncs in history** |
| baseline approval | `sre` synced prod to `0.1.3` |
| release 2 | `0.1.4` built and tagged (patch bump) |
| dev deploy | git commit `94c9810` -> dev Synced/Healthy, `/version` reports `0.1.4` |
| stage promote | git commit `83a8923` -> stage Synced/Healthy, `/version` reports `0.1.4` |
| prod gate | commit `0e9b785`, prod stayed on `0.1.3`, developer sync denied: `PermissionDenied ... applications, sync, prod/prod-delivery-app, sub: dev` |
| prod approval | `sre` synced prod to `0.1.4`, approval recorded |
| self-heal | `kubectl scale --replicas=5` reverted to git's `2` in **0.5 s** (ms timestamps in evidence) |
| access control | read-only kubeconfig denied delete/scale/secrets; argocd RBAC matrix 0 unexpected results |
| notifications | 45+ events stored; **10** delivered by Argo CD's own controller |
| verification | **15/15 checks passed** |

Evidence: `artifacts/audit/trail.md`, `artifacts/audit/trail.jsonl`,
`artifacts/audit/selfheal.json`, `artifacts/audit/rbac/*.json`,
`artifacts/run.env`, `reports/*.txt`.

---

## The repositories

In production these are two repositories with two audiences: application
developers own the first, platform owns the second.

```
app repository                        GitOps repository (gitops/ in this repo)
├── app/            the service       ├── bootstrap/     AppProjects + ApplicationSets
├── .github/        CI workflows      ├── charts/        Helm chart
├── scripts/        shared logic      └── envs/          one values file per env+service
└── tests/
```

`scripts/next-version.sh`, `lint-commit-message.sh` and `gitops-bump.sh` are
shared between CI and the local demo on purpose: the demo is not a separate
implementation of the pipeline, it is the same logic with a local registry.

The demo seeds `artifacts/git-server/gitops.git` from `gitops/` once, then the
GitOps repository owns its own history — the automation commits to it exactly as
it would to a remote branch.

---

## Sync waves and hooks

Ordering is declared, not implied by object type:

| Wave | Object | Why |
|---|---|---|
| `-2` | Namespace | must exist before anything namespaced |
| `0` | ConfigMap | configuration before the workload that reads it |
| `0` (PreSync hook) | migration Job | completes before any wave is applied |
| `1` | Deployment, Service | consumes the above |
| `0` (PostSync hook) | smoke-test Job | fails the sync if `/version` does not answer |

Waves are visible in `argocd app get dev-delivery-app` and in the sync result.

---

## Release versioning

`scripts/next-version.sh` derives the next version from conventional commits:

| Commits since last `vX.Y.Z` | Result |
|---|---|
| `feat(api)!:` or `BREAKING CHANGE` | major |
| `feat:` | minor |
| `fix:`, `perf:`, `refactor:` | patch |
| only `chore:`/`docs:` | unchanged (no release) |

`tests/test-semver.sh` and `tests/test-commit-lint.sh` exercise the rule with
fixtures; CI runs the same scripts.

---

## CI/CD

| Workflow | Trigger | Effect |
|---|---|---|
| `pr-build.yml` | pull request | conventional-commit check on the PR title, `go vet`/`go test`, image build without push, `helm lint`, render per environment, `kubeconform`, `yamllint`, guardrail invariants |
| `release.yml` | push to main (app paths) | derive version → build/push → tag |
| `gitops-image-bump.yml` | tag `v*` | updates the env values file and opens a **real PR** on the GitOps repository |

The local demo has no GitHub token and no `gh` CLI, so the bump step creates a
real branch and commit in the local GitOps repository and writes a PR record
(`artifacts/audit/change-*.json`) instead of opening a PR. The workflow file is
the real implementation for a GitHub-hosted run.

### Registry: local by default, ECR as a variant

The demo pushes to `localhost:5051` (a `registry:2` container the cluster pulls
from through a containerd mirror). `release.yml` also contains a `publish-ecr`
job, enabled with `REGISTRY_KIND=ecr`, that authenticates through **GitHub OIDC**
and assumes an AWS role — no long-lived AWS keys. The role needs only
`ecr:GetAuthorizationToken` plus push/pull on the one repository.

Switching the demo itself to ECR means changing `image.repository` in the three
values files and providing registry credentials as a pull secret; the chart and
ApplicationSets need no changes.

---

## Notifications

Argo CD's notifications controller posts to the mock receiver, and the pipeline
scripts post their own events. Payloads are Slack-shaped (`text`, `attachments`),
so replacing the URL with a real incoming webhook is a one-line change in
`argocd/values.yaml`.

| Source | Example event |
|---|---|
| `webhook` (Argo CD) | `✅ Argo CD synced stage-delivery-app to revision abc1234` |
| `pipeline` | `dev: delivery-app 0.1.1 committed to gitops (abc1234)` |
| `approval` | `✅ sre approved prod delivery-app 0.1.1 (abc1234)` |
| `selfheal` | `🩹 kubectl drift on delivery-app (5 replicas) reverted to git (2) in 22s` |
| `rbac` | `🔐 access-control checks passed ...` |

Events are stored in `artifacts/slack/events.jsonl` on the host (bind-mounted, so
they survive pod restarts) and rendered at `GET /` on the receiver.

---

## Evidence

Every run writes to `artifacts/` (machine-readable) and `reports/`
(command transcripts, stable + timestamped copies).

| File | Content |
|---|---|
| `artifacts/run.env` | version, commit, image, digest for this release |
| `artifacts/audit/trail.md` | audit trail: app state + chronological events |
| `artifacts/audit/trail.jsonl` | same events, one JSON object per line |
| `artifacts/audit/deploy-{dev,stage,prod}.json` | what each environment actually ran, incl. live `/version` output |
| `artifacts/audit/selfheal.json` | drift value, revert value, elapsed seconds |
| `artifacts/audit/rbac/prod-sync-denied.json` | the real denial message from the API server |
| `artifacts/audit/rbac/rbac-matrix.json` | kubeconfig and Argo CD RBAC matrix |
| `artifacts/audit/approval-prod.json` | who approved which revision, when |
| `artifacts/readonly-kubeconfig.yaml` | the kubeconfig handed to humans |
| `reports/*.txt` | captured stdout of every phase |

---

## The read-only kubeconfig

`infra/readonly-rbac.yaml` binds a dedicated ServiceAccount to an explicit
allow-list ClusterRole. It grants `get/list/watch` on workloads, config and
Argo CD objects, and **nothing else** — notably not `secrets`, which read-only
access would still expose. `scripts/82-test-rbac.sh` mints a token, builds the
kubeconfig, and asserts that reads succeed while delete/scale/secret access are
forbidden.

---

## What is simulated, and what is real

| Piece | Demo | In production |
|---|---|---|
| Git host | local bare repo + `git daemon` | GitHub/GitLab over HTTPS |
| Registry | local `registry:2` | ECR (variant included) or any OCI registry |
| Slack | mock receiver, Slack-shaped payload | real incoming webhook |
| PR for image bumps | branch + commit + PR record artifact | real PR via `peter-evans/create-pull-request` |
| Argo CD | real, in-cluster | real, in-cluster |
| Sync waves, hooks, RBAC, self-heal, sync windows | real | real |

Everything that decides whether a change reaches production is genuinely
enforced. Only the surrounding services are local.

---

## Requirements

Docker (running), kind, kubectl, helm, argocd CLI, git, GNU make, go 1.23, python,
jq, kubeconform, yamllint. On Windows run everything from **Git Bash** (the
Makefile uses `SHELL := bash`); the scripts call the Windows binaries, so
`bash` must resolve to Git Bash rather than WSL.

## Teardown

```bash
make teardown   # deletes the kind cluster, stops the registry container
```

Evidence in `artifacts/` and `reports/` is intentionally kept.

---

## Repository map

```
app/                     Go service, tests, Dockerfile
argocd/values.yaml       Argo CD install: insecure server, accounts, RBAC, notifications
gitops/root-app.yaml     the app of apps (applied exactly once)
gitops/bootstrap/        AppProjects and ApplicationSets
gitops/charts/           Helm chart with waves and hooks
gitops/envs/             one values file per environment
infra/                   git-daemon, mock-slack, read-only RBAC, namespaces
scripts/                 00..99 pipeline phases + shared logic
tests/                   fixtures for the release logic
.github/workflows/       pr-build, release, gitops-image-bump
```
