# GlueOps fork of system-upgrade-controller

## What this is

[rancher/system-upgrade-controller](https://github.com/rancher/system-upgrade-controller) plus one
patch: a Plan's `spec.window` is a per-node start gate. Upstream checks the window only while no node
is applying, so a rollout that starts inside the window keeps starting nodes after it closes. Here no
node starts outside the window; a node already in `status.applying` finishes, including Job retries.

The patch is commit [`dae3bc5f37ecdb5296b74950affcb28f2d9bc3f9`](https://github.com/GlueOps/system-upgrade-controller/commit/dae3bc5f37ecdb5296b74950affcb28f2d9bc3f9).
The only thing published is the image `ghcr.io/glueops/system-upgrade-controller`: release tags
`<upstream tag>-glueops.<N>`, and a test tag `sha-<full commit>` for every commit pushed to a branch.

## Hard rules

- Image only. No Helm chart (`charts/`, if upstream has one, stays as upstream), no GitHub Release,
  no release assets, never a `latest` tag.
- No other behaviour change, and no CRD, API or manifest schema change.
- No PRs or issues against rancher/system-upgrade-controller. Push only to GlueOps/system-upgrade-controller.
- Docker and k3d only. Go, linters, kubectl and ginkgo run in containers; clusters are k3d clusters.
- `strict-window` is always one upstream release tag plus exactly two commits:
  1. the patch: the code change with its unit and e2e tests;
  2. fork tooling: workflows, `GNUmakefile`, `scripts/e2e-k3d`, `scripts/install-k3d`, `scripts/image-exists`, the stages at
     the end of `package/Dockerfile`, `.github/renovate.json`, `AGENTS.md`, `CLAUDE.md`, the README section.

  A later change is folded into the commit it belongs to. Never merge upstream `master` into the branch.
- Tags are `<upstream tag>-glueops.<N>`, e.g. `v0.21.1-glueops.1`. The core version is the upstream tag
  the branch is based on, never invented or bumped. N starts at 1 on each upstream tag and goes up by 1
  per build. Git tag and image tag are identical and point at the same commit. Never move, reuse or
  overwrite a tag.
- No new Go module dependencies: `go.mod` and `go.sum` stay as upstream.
- Do not weaken, skip or delete a test to make it pass.

## Repo map (fork-owned files)

| Path | What |
|---|---|
| `pkg/upgrade/plan/window.go`, `window_test.go` | the gate as a pure function, and its table-driven unit tests |
| `pkg/upgrade/handle_upgrade.go` | the only upstream Go file edited: calls the gate after node selection |
| `e2e/suite/plan_window_test.go` | e2e cases a to e, one Ginkgo label per worker |
| `GNUmakefile` | fork targets; includes upstream's `Makefile`, which is not edited. Holds `UPSTREAM_TAG` |
| `scripts/e2e-k3d` | the e2e runner: one k3d cluster per worker. Holds the k3d and K3s pins |
| `scripts/install-k3d` | installs the pinned k3d on CI runners |
| `package/Dockerfile` | upstream's, with `unit-test`, `golangci-lint` and `validate` stages appended |
| `.github/workflows/test.yml`, `image.yml`, `dev-image.yml` | the only workflows; upstream's are deleted |
| `scripts/image-exists` | tells the image workflows whether a tag is already on GHCR |

## Build and test

| Command | What it does |
|---|---|
| `make fork-image` | build `ghcr.io/glueops/system-upgrade-controller:dev` for this machine |
| `make fork-check` | golangci-lint, `go fmt`, unit tests and the image build, concurrently, in containers |
| `make e2e-k3d` | build once, then every e2e worker in parallel, each on its own k3d cluster (1 server, 3 agents) |
| `make e2e-k3d PARALLEL=1` | the same, one cluster at a time |
| `make e2e-k3d CASE=per-node-gate` | one worker; add `FOCUS='<regex>'` to narrow it to matching specs |
| `make e2e-k3d KEEP=1` | leave the clusters up; get a kubeconfig with `k3d kubeconfig get <name>` |
| `make e2e-k3d-regression` | case f only |
| `make e2e-k3d-clean` | delete every `suc-e2e-*` cluster and test container, from any run |

`PARALLEL` defaults to the number of workers, capped by CPUs. A full parallel run takes about 7 minutes,
a serial one about 20. The runner checks inotify limits and Docker address pools first and stops with the
exact host change if they are too low. Output is in `dist/e2e/<run-id>/<worker>/`: `test.log` (Ginkgo),
`worker.log` (cluster setup), `plan-events.txt`, `plans.yaml`, `objects.txt`, `nodes.txt`, and
`controller-<namespace>.log` for a failed spec, whose namespace is kept until the cluster is deleted.

Each worker deploys upstream's CRD and manifest with only the image overridden and waits for it to roll
out. The specs themselves run against the controller that upstream's e2e framework deploys per test
namespace, because the manifest's controller only watches its own namespace.

What each worker proves (the windows are real clock time, in UTC, built from the time the spec starts):

| Worker | Case | Proves |
|---|---|---|
| `start-gate` | a | a Plan created before its window opens reports Waiting and has no Job until the window opens |
| `per-node-gate` | b | with a window that closes during the first node, that Job finishes and its node is uncordoned, no other node gets a Job, a label or a cordon, and the Plan reports Waiting, not Complete |
| | c | when the window is moved to reopen, the remaining nodes are upgraded and the Plan completes |
| `failure-retry` | d | a pod that fails just before the window closes is retried in the same Job after it closes, succeeds, and the node is uncordoned; a version change while the Plan then waits starts no node |
| `no-window` | e | a Plan without a window goes through all nodes back to back and never waits |
| `upstream` | | upstream's own specs still pass. Its cluster has one agent, like upstream's e2e cluster: those specs assert one Job per Plan |
| `regression` | f | case b fails against the unmodified upstream image `rancher/system-upgrade-controller:$UPSTREAM_TAG` on the "Job was created after the window closed" assertion. If this worker fails, upstream has changed the window behaviour: stop and ask whether the patch is still needed |

A waiting Plan has an empty `status.applying`. The window's end time is inclusive through its whole second.

## CI and release

`test.yml` runs `make fork-check` and one e2e job per worker on pull requests and on pushes to
`strict-window`. `image.yml` runs on `v*-glueops.*` tags: it checks the tag against the rules above, runs
`test.yml`, then builds linux/amd64 and linux/arm64 and pushes the image with `GITHUB_TOKEN`. It refuses
to push a tag that already exists.

`dev-image.yml` pushes `ghcr.io/glueops/system-upgrade-controller:sha-<full commit>` for every commit
pushed to a branch of this repository, without waiting for the tests, so a branch can be tried on a
cluster. These images are not releases and are never cleaned up automatically.

To cut a rebuild on the same upstream tag (N + 1):

```bash
git fetch origin --tags
git tag -l 'v0.21.1-glueops.*'                      # git tags already used
gh api '/orgs/GlueOps/packages/container/system-upgrade-controller/versions' \
  --paginate -q '.[].metadata.container.tags[]'     # image tags already used
git checkout strict-window && git pull --ff-only
git tag v0.21.1-glueops.<next unused N>
git push origin v0.21.1-glueops.<N>                 # one tag, never --tags
gh run watch "$(gh run list --workflow image.yml --limit 1 --json databaseId -q '.[0].databaseId')"
docker logout ghcr.io && docker pull ghcr.io/glueops/system-upgrade-controller:v0.21.1-glueops.<N>
```

## Resync with a new upstream release

```bash
# a. upstream remote and tags
git remote get-url upstream || git remote add upstream https://github.com/rancher/system-upgrade-controller.git
git fetch upstream --tags

# b. pick the new release tag: a release, never master, never a pre-release unless the owner asks
OLD=v0.21.1 NEW=<new upstream tag>

# c. rebase so the branch is again the tag plus the two commits
git checkout strict-window
git rebase --onto "$NEW" "$OLD"
```

- d. Conflicts: re-apply the patch by intent (per-node start gate), not by forcing the old diff. If
  upstream changed or fixed the window logic in `handle_upgrade.go`, stop and ask the owner whether the
  patch is still needed. Deleted workflows that upstream edited resolve with `git rm`.
- e. Re-review `.github/workflows`: delete any workflow upstream added; only `test.yml`, `image.yml` and
  `dev-image.yml` may exist (CI checks this). Workflows on the fork's `master` are disabled in the repository's Actions
  settings; disable any new one there too.
- f. Update `UPSTREAM_TAG` in `GNUmakefile` and the patch commit link at the top of this file, folding
  both into the tooling commit. Check `git rev-list --count "$NEW"..HEAD` prints 2 and
  `git diff "$NEW" -- go.mod go.sum` is empty. Then run `make fork-check` and `make e2e-k3d`.
- g. Publish:

```bash
git push --force-with-lease origin strict-window   # allowed for this step only; old releases stay reachable by tag
git tag "$NEW-glueops.1" && git push origin "$NEW-glueops.1"
docker logout ghcr.io && docker pull "ghcr.io/glueops/system-upgrade-controller:$NEW-glueops.1"
```

Resync report checklist:

```
- [ ] New upstream tag: ...   Previous: ...
- [ ] strict-window = <tag> + 2 commits; go.mod and go.sum unchanged
- [ ] Patch conflicts: none / re-applied by intent (describe)
- [ ] Upstream window logic unchanged (regression worker still passes)
- [ ] .github/workflows holds only test.yml, image.yml and dev-image.yml; new upstream workflows disabled on master
- [ ] make fork-check and make e2e-k3d pass (paste the summary table)
- [ ] Tag <tag>-glueops.1 pushed; image workflow green; digest: ...
- [ ] Anonymous pull works
- [ ] UPSTREAM_TAG and the patch link in AGENTS.md updated
```

## Decisions

- The Waiting event text is upstream's and stays, although it now also appears mid-rollout.
- A Plan that goes to Waiting clears `status.applying`, so a version change while it waits cannot restart
  a finished node outside the window.
- The upstream manifest is deployed in e2e as a rollout check only; specs use the framework's controller.
- A Plan holding nodes back while others finish is re-checked every minute (needed for concurrency > 1).
- The `upstream` e2e worker runs on 1 server + 1 agent; every other worker on 1 server + 3 agents.
- Case f runs on every CI run, not only at resync.
- Every pushed branch commit gets an untested `sha-<commit>` image; only `-glueops.<N>` tags are releases.
- `GNUmakefile` wraps upstream's `Makefile`, and upstream's sonobuoy `make e2e` is not used.
- Renovate is off (`.github/renovate.json`): dependency updates come from upstream releases.
- The org ruleset on default branches requires pull requests and blocks force-pushes, so the resync
  force-push needs the owner. A tag ruleset on `v*-glueops.*` (restrict creation, block update and
  deletion) is recommended but not applied.
