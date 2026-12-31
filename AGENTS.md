# GlueOps fork of system-upgrade-controller

## What this is

[rancher/system-upgrade-controller](https://github.com/rancher/system-upgrade-controller) plus four
behaviour patches:

1. **Window gate.** A Plan's `spec.window` is a per-node start gate. Upstream checks the window only
   while no node is applying, so a rollout that starts inside the window keeps starting nodes after it
   closes. Here no node starts outside the window; a node already in `status.applying` finishes,
   including Job retries.
2. **Version hold.** While a node is being upgraded, the Plan keeps its version and hash: a new
   `spec.version`, channel version or Secret is adopted only once no node in `status.applying` has a Job
   for the Plan's current hash that has not failed. Upstream adopts it at once and queues a second Job
   for the node behind the running one (observed on v0.21.1). From its code, for a new version it then
   deletes the first Job at that Job's next status change or the two-hourly resync, before handling
   completion, so the node is not labelled or uncordoned for it; for a changed Secret the first Job
   finishes normally and the node is then upgraded a second time. A failed or missing Job does not hold
   anything back, so a fixed version still gets a failed node going. To let go of a hold by hand, delete
   the Job: the Plan is re-checked every minute while it holds. The Plan shows a hold it can tell
   without asking a channel as a `Held` event and in the message of its `LatestResolved` condition.
3. **Rounds.** A Plan that follows a `spec.channel` stays on one version for a whole round. Once a
   node has started on a version (it carries the hash, or a Job exists for it), a newer one from the channel is adopted only when the Plan is
   `Complete`, however many windows that takes; a failed Job does not release it, so the newer
   version waits for a person. A version no node has started on is simply replaced by a newer one. Upstream
   adopts whatever the channel says the next time it asks. The Plan says what it holds with a `Held`
   event and in the `LatestResolved` message. A `spec.version` or Secret changed by hand is not held
   by this, only by the version hold. Two Plan annotations give a person control; with either, a
   node that is being upgraded finishes first:
   - `glueops.upgrade.cattle.io/pause` (any value but `false`) starts no node until it is removed
     (`Complete` reason `Paused`).
   - `glueops.upgrade.cattle.io/abandon-round: <the Plan's status.latestVersion>` starts no further
     node for that version (reason `Abandoned`) and lets the next channel version in without waiting
     for the round. It names the version, so it applies to that round only and can stay on the Plan.
     A value that does not match does nothing.

   Three smaller changes make a channel safe to follow. The request has a 30 second timeout;
   upstream has none. The channel is asked once per polling interval (kept in memory); upstream
   asks on every sync once the interval has passed. An answer that is not a version is refused with a `ResolveFailed`
   event: one that cannot be a label value, or that is a part of the channel URL, which is what
   upstream makes of a renamed repository (`latest`) or one without releases (`releases`). A captive portal or proxy that redirects to some
   other one-word path is not caught.
4. **Overnight windows.** `spec.window.days` are the days a window opens on, so `monday`, 21:00 to 03:00,
   is open from Monday 21:00 to Tuesday 03:00. Upstream checks the current day: that window is open on
   Monday from 00:00 to 03:00 and from 21:00 to midnight. Windows within one day are the same in both.

`git diff "$(sed -n 's/^UPSTREAM_TAG := //p' GNUmakefile)" main` shows everything the fork changes today.

Two things are published, both by release tag `<upstream tag>-glueops.<N>`:
- the image `ghcr.io/glueops/system-upgrade-controller:<tag>`, plus a test tag `sha-<full commit>` for
  every commit pushed to a branch;
- the Helm chart `oci://ghcr.io/glueops/system-upgrade-controller/system-upgrade-controller`, version
  `<tag without its v>`, which installs that image by default, plus a test version
  `0.0.0-sha-<full commit>` for every commit pushed to a branch.

Each release also gets a GitHub Release with its notes, made by hand.

## Hard rules

- An image and one chart, plus a GitHub Release that holds only the notes: no release assets, never a
  `latest` image tag.
- The fork's chart is `charts/glueops-system-upgrade-controller/` (chart name `system-upgrade-controller`),
  built from upstream's `manifests/`. `charts/system-upgrade-controller/`, once upstream ships it, is
  Rancher's own chart: it binds cluster-admin and hard-codes `cattle-system`. Never edit, install or
  publish it, and never copy files from it; it stays identical to the upstream tag.
- With default values the fork's chart renders exactly upstream's manifests (CI checks this). A GlueOps
  preference goes in the consumer's values, not in the chart's defaults; GlueKube OS patching is in the
  chart but off by default (`osPatch.enabled`).
- The scripts in `charts/glueops-system-upgrade-controller/files/os-patch/` drain, patch and reboot
  production nodes. A change to one comes with a case in `test/os-patch/` and is called out in the PR.
  The example Plan mounts their Secret with `ignoreUpdates: true`, so a changed script starts no patch
  round and is first used by the next round; never take that setting out of the example.
- No behaviour change other than the patches listed under "What this is". Each makes its decisions in pure
  functions with unit tests under `pkg/upgrade/plan/`, keeps any controller code in a file of its own
  under `pkg/upgrade/` (not unit tested: keep it thin), is called from as few lines of `handle_upgrade.go` as it takes, and has an e2e
  worker and a regression worker proving the e2e case fails on unmodified upstream. A new one needs the owner's
  decision. No CRD, API or manifest schema change: fork-only configuration, if ever needed, is a
  controller setting or a Plan annotation whose key contains `cattle.io/` (others are copied to Jobs).
- The "GlueOps fork" section at the top of `README.md` is how a person learns what this fork does
  differently from upstream, without reading code. Any change to a behaviour patch, an annotation, the
  image or the chart updates its comparison table and notes in the same PR, in plain words and
  describing the current state only. If the section and the code disagree, that is a bug.
- No PRs or issues against rancher/system-upgrade-controller. Push only to GlueOps/system-upgrade-controller.
- Docker and k3d only. Go, linters, kubectl and ginkgo run in containers; clusters are k3d clusters.
- `main` is an upstream release tag plus GlueOps commits. Every change lands by pull request. Upstream
  comes in only by merging a release tag (see Resync); never merge upstream `master`, and never a
  pre-release unless the owner asks. The fork's `master` branch is upstream's and is not used.
- Keep the fork's footprint small so resyncs stay easy: prefer new files over edits to upstream files.
  The upstream files edited today are `pkg/upgrade/handle_upgrade.go`, `pkg/upgrade/controller.go` and
  `main.go` (the `SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS` setting: one field, one call, one flag),
  `package/Dockerfile` (stages appended at the end), `README.md` (one section), `.github/renovate.json`,
  and the deleted workflows.
- Tags are `<upstream tag>-glueops.<N>`, e.g. `v0.21.1-glueops.1`; the chart version drops the `v`
  (`0.21.1-glueops.1`), because Helm only lists and ranges over plain SemVer. The core version is the upstream tag
  `main` is based on (`UPSTREAM_TAG` in `GNUmakefile`), never invented or bumped. N starts at 1 on each
  upstream tag and goes up by 1 per build. Git tag and image tag are identical and point at the same
  commit on `main`. Never move, reuse or overwrite a tag or a chart version. A chart-only fix is a new N,
  which rebuilds the image too.
- No new Go module dependencies: `go.mod` and `go.sum` stay as upstream.
- Do not weaken, skip or delete a test to make it pass.

## Repo map (fork-owned files)

| Path | What |
|---|---|
| `pkg/upgrade/plan/window.go`, `window_test.go` | the window gate and the days of an overnight window as pure functions, and their table-driven unit tests |
| `pkg/upgrade/plan/hold.go`, `hold_test.go`, `pkg/upgrade/hold.go` | the version hold: which nodes are in progress (pure, unit tested), and the controller method that lists the Plan's Jobs and reports what is held |
| `pkg/upgrade/plan/round.go`, `round_test.go`, `pkg/upgrade/round.go` | the round rules, the check on what a channel answers and the two annotations (pure, unit tested), and the controller methods: asking the channel once per interval with a timeout, reporting what is held, stopping a Plan |
| `pkg/upgrade/crd.go` | the `SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS` setting: registers the CRD as upstream does or, with the setting `false`, only waits for it to be established. `main.go` holds the flag and `controller.go` the `SkipCRDs` field and the call |
| `pkg/upgrade/handle_upgrade.go` | the only upstream Go file edited for the behaviour patches: calls the hold before resolving a version, the channel wait, request and round rule where a channel version is resolved, and the stop and the gate after node selection |
| `e2e/suite/plan_window_test.go` | the fork's e2e cases, one Ginkgo label per worker |
| `GNUmakefile` | fork targets; includes upstream's `Makefile`, which is not edited. Holds `UPSTREAM_TAG` |
| `scripts/e2e-k3d` | the e2e runner: one k3d cluster per worker. Holds the k3d and K3s pins |
| `scripts/install-k3d` | installs the pinned k3d on CI runners |
| `scripts/image-exists` | tells the image workflows whether a tag is already on GHCR |
| `package/Dockerfile` | upstream's, with `unit-test`, `golangci-lint` and `validate` stages appended |
| `charts/glueops-system-upgrade-controller/` | the fork's chart. `crds/` holds the generated CRD plus one Argo CD annotation, written by `scripts/chart crd` |
| `charts/glueops-system-upgrade-controller/files/os-patch/` | GlueKube OS patching: the scripts for the `os-patch-scripts` Secret (`prepare.sh`: the etcd gate and the capped drain; `upgrade.sh`: holds, dist-upgrade, reboot) and the alerts |
| `test/os-patch/`, `scripts/os-patch-test` | tests of those scripts with stubs for kubectl, apt and reboot, run in the images the example Plan uses, plus shellcheck |
| `charts/glueops-system-upgrade-controller/examples/os-patch-values.yaml` | the values GlueOps deploys with; `os-patch-rendered.yaml` beside it records what they render, and CI fails if that changes (`scripts/chart rendered` rewrites it) |
| `charts/glueops-system-upgrade-controller/OS-PATCHING.md`, `examples/os-patch-plans.yaml` | the OS patching runbook (the alerts link to it) and the example Plan. Keep both in step with the README's fork section |
| `scripts/chart` | checks, packages, pushes and pulls the chart. Holds the helm pin |
| `.github/workflows/test.yml`, `image.yml`, `dev-image.yml`, `cleanup.yml` | the only workflows; upstream's are deleted |

## Build and test

| Command | What it does |
|---|---|
| `make fork-image` | build `ghcr.io/glueops/system-upgrade-controller:dev` for this machine |
| `make fork-check` | golangci-lint, `go fmt`, unit tests, the chart checks, the OS patching script tests and the image build, concurrently, in containers |
| `make fork-os-patch-test` | the OS patching scripts only: shellcheck, then `upgrade.sh` in `ubuntu:24.04` and `prepare.sh` in `alpine/k8s`, against stubs |
| `make fork-chart-check` | the chart only: `helm lint`, its default render against `kustomize build .`, its CRD against the generated one, and tests of its values |
| `make fork-chart TAG=<tag>` | package the chart for a release into `dist/chart/` |
| `make e2e-k3d` | build once, then every e2e worker in parallel, each on its own k3d cluster (1 server, 3 agents) |
| `make e2e-k3d PARALLEL=1` | the same, one cluster at a time |
| `make e2e-k3d CASE=per-node-gate` | one worker; add `FOCUS='<regex>'` to narrow it to matching specs |
| `make e2e-k3d KEEP=1` | leave the clusters up; get a kubeconfig with `k3d kubeconfig get <name>` |
| `make e2e-k3d-regression` | case f only. The others are `make e2e-k3d CASE=regression-guard`, `CASE=regression-round` and `CASE=regression-night` |
| `make e2e-k3d-clean` | delete every `suc-e2e-*` cluster, test container and leftover image, from any run |

`PARALLEL` defaults to the number of workers, capped by CPUs. A full parallel run takes about 7 minutes,
a serial one about 22. The runner checks inotify limits and Docker address pools first and stops with the
exact host change if they are too low. Output is in `dist/e2e/<run-id>/<worker>/`: `test.log` (Ginkgo),
`worker.log` (cluster setup), `plan-events.txt`, `plans.yaml`, `objects.txt`, `nodes.txt`, and
`controller-<namespace>.log` for a failed spec, whose namespace is kept until the cluster is deleted.

Each worker deploys upstream's CRD and manifest with only the image overridden and waits for it to roll
out; the `no-window` worker installs the fork's chart instead (with its CRD) and checks that a settings
change replaces the controller pod. The specs themselves run against the controller that upstream's e2e framework deploys per test
namespace, because the manifest's controller only watches its own namespace.

What each worker proves (the windows are real clock time, in UTC, built from the time the spec starts):

| Worker | Case | Proves |
|---|---|---|
| `start-gate` | a | a Plan created before its window opens reports Waiting and has no Job until the window opens |
| `per-node-gate` | b | with a window that closes during the first node, that Job finishes and its node is uncordoned, no other node gets a Job, a label or a cordon, and the Plan reports Waiting, not Complete |
| | c | when the window is moved to reopen, the remaining nodes are upgraded and the Plan completes |
| `failure-retry` | d | a pod that fails just before the window closes is retried in the same Job after it closes, succeeds, and the node is uncordoned; a version change while the Plan then waits starts no node |
| `no-window` | e | a Plan without a window goes through all nodes back to back and never waits |
| `overnight` | | after midnight, a window that opened the day before is still open, and one that opens later the same day is not open yet. The window's time zone is chosen so that it is between 01:00 and 02:00 there whenever the spec runs |
| `held-back` | | with concurrency 2, a node held back while another is still running starts within a minute of the window reopening. This guards the controller's one-minute re-check; a node status update in that minute would also start the node, so a pass is strong but not absolute proof |
| `version-guard` | | a version change while a node is being upgraded is held: the Job is untouched, no second Job appears, the node ends on the version it was being upgraded to, and only then is the new version adopted and rolled out, with one `Held` event and the hold message gone. A node whose Job failed does not hold a new version back and is retried with it. Deleting the Job of a held Plan lets the new version through at the one-minute re-check |
| `rounds` | | with a channel: a version released mid-round is held while the Plan is paused with a node done, the Plan says `Paused` and starts nothing, and after the pause is removed the round finishes before a round for the new version runs. An abandoned round starts no further node and the new version is adopted without it completing. A channel version is not adopted while a node's Job has failed, until the round is abandoned. Of two versions released mid-round only the newer gets a round. A channel answer that is not a version is refused with a `ResolveFailed` event. Not covered by any spec: that the channel is asked only once per interval, that a failed request is retried, and that a stopped Plan leaves a failed node alone |
| `upstream` | | upstream's own specs still pass. Its cluster has one agent, like upstream's e2e cluster |
| `regression` | f | case b fails against the unmodified upstream image `rancher/system-upgrade-controller:$UPSTREAM_TAG` on the "Job was created after the window closed" assertion. If this worker fails, upstream has changed the window behaviour: stop and ask whether the patch is still needed |
| `regression-guard` | | the first `version-guard` case fails against the unmodified upstream image on the "new version was adopted while a Job was upgrading a node" assertion. If this worker fails, upstream has changed how it adopts versions: stop and ask whether the hold is still needed |
| `regression-round` | | the first `rounds` case fails against the unmodified upstream image on the "channel version was adopted before the round was complete" assertion. If this worker fails, upstream has changed how it follows a channel: stop and ask whether the round rule is still needed |
| `regression-night` | | the first `overnight` case fails against the unmodified upstream image on the "no Job was created after midnight in a window that opened the day before" assertion. If this worker fails, upstream has changed how it reads `days`: stop and ask whether the patch is still needed |

A waiting Plan has an empty `status.applying`. The window's end time is inclusive through its whole second.

### Known flakes in upstream's specs (do not spend time on these)

Both were reproduced on 2026-12-01 with the unmodified `rancher/system-upgrade-controller:v0.21.1`
image, 12 runs of the `upstream` worker each, so neither comes from the patch.

- **Three agents: 6 of 12 runs failed.** Upstream's specs wait for "at least one finished Job" with a
  5 second poll and then assert exactly one. On more than one eligible node the Plan moves on within
  seconds and the poll sees two. This is why the `upstream` worker uses a single agent. Do not run
  upstream's specs on the 3-agent clusters.
- **One agent: 1 of 12 runs failed**, a different spec each time, with "timed out waiting for the
  condition". It is a race in upstream's controller: every Job is first created paused, deleted by the
  Job handler as out of turn, and created again on the next pass. When that pass runs before the
  delete has landed, it patches the existing Job instead of creating one; the delete then removes it,
  and nothing recreates it until the Plan changes. Signature: the Plan has a `SyncJob` event
  and a node in `status.applying` but no Job, and `controller-<namespace>.log` has one
  `DesiredSet - Created` followed by `DesiredSet - Patch` for that Job. If the `upstream` worker fails
  with this signature, re-run it. Any other failure is real. The same race exists in production
  upstream; fixing it is outside this fork's scope unless the owner asks.

## CI and release

`test.yml` runs `make fork-check` and one e2e job per worker on pull requests and on pushes to `main`.
`image.yml` runs on `v*-glueops.*` tags: it checks that the tag is `<UPSTREAM_TAG>-glueops.<N>`, sits on
`main`, and has the upstream tag as an ancestor; runs `test.yml`; then builds linux/amd64 and
linux/arm64 and pushes the image with `GITHUB_TOKEN`; then it packages and pushes the chart, and pulls it
back anonymously. It refuses to push an image tag or a chart version that already exists. If a job after
the image fails, use "Re-run failed jobs" (`gh run rerun <id> --failed`): re-running every job stops at
the image, which already exists. A new GHCR package can start private: if the anonymous chart pull
fails, make the package public in its settings on GitHub and re-run that job.

`dev-image.yml` pushes `ghcr.io/glueops/system-upgrade-controller:sha-<full commit>` for every commit
pushed to a branch of this repository, and the chart at version `0.0.0-sha-<full commit>` that installs
it, without waiting for the tests, so a branch can be tried on a cluster. They are not releases.

`cleanup.yml` deletes those test builds every day once they are 5 days old, counted from the push:
image tags `sha-*` and chart versions `0.0.0-sha-*`, and nothing else (`*-glueops.*` is excluded
outright).
- Anything pinned to a test build stops working after 5 days: a node without the image cached fails to
  pull it, and the chart can no longer be fetched. To get one back, push the commit to a branch again
  and `dev-image.yml` rebuilds it; to keep a build, cut a release.
- On a pull request that changes the workflow it deletes nothing and ignores the age limit, so its log
  lists every tag the patterns match. `gh workflow run cleanup.yml --repo GlueOps/system-upgrade-controller
  -f dry-run=true` also deletes nothing, but keeps the 5 day limit.
- Deleting needs each package to give this repository the Admin role in its settings ("Manage Actions
  access"); without it the run fails and deletes nothing.
- GitHub disables a schedule after 60 days without repository activity. If test builds pile up, run
  `gh workflow enable cleanup.yml --repo GlueOps/system-upgrade-controller`.

To cut a release (N + 1 on the current upstream tag) once the change is merged to `main`:

```bash
R=GlueOps/system-upgrade-controller                 # always name the fork: plain gh resolves to rancher here
git fetch origin --tags
git checkout main && git pull --ff-only
U=$(sed -n 's/^UPSTREAM_TAG := //p' GNUmakefile)
git tag -l "$U-glueops.*"                           # git tags already used
gh api "/orgs/GlueOps/packages/container/system-upgrade-controller/versions" \
  --paginate -q '.[].metadata.container.tags[]'     # image tags already used
T="$U-glueops.<next unused N>"
git tag "$T" && git push origin "$T"                # one tag, never --tags
gh run watch --repo "$R" "$(gh run list --repo "$R" --workflow image.yml --limit 1 --json databaseId -q '.[0].databaseId')"
docker logout ghcr.io && docker pull "ghcr.io/glueops/system-upgrade-controller:$T"
make fork-pull-chart TAG="$T"                       # the chart, anonymously
gh release create "$T" --repo "$R" --verify-tag --title "$T" --generate-notes \
  --notes-start-tag "<previous -glueops release>" --notes-file "<file with what to check before upgrading, or leave out>"
```

Create the GitHub Release by hand, last, when the image and the chart both pull. Its notes are the only
changelog: if existing Plans or values behave differently after the upgrade, say at the top what to check.

## Resync with a new upstream release

`main` is protected by the organization's ruleset: changes need a pull request with an approval, and
force-pushes are blocked. So a resync merges the new upstream release tag into `main` through a PR; it
is never a rebase.

```bash
# a. upstream remote and tags
git remote get-url upstream || git remote add upstream https://github.com/rancher/system-upgrade-controller.git
git fetch upstream --tags
git fetch origin

# b. pick the new release tag: a release, never master, never a pre-release unless the owner asks
NEW=<new upstream tag>

# c. merge that tag into a branch off main
git checkout -b "resync/$NEW" origin/main
git merge --no-ff "$NEW"
```

- d. Conflicts: resolve each patch by intent (per-node start gate; an overnight window belongs to
  the day it opens on; no new version while a node is in progress; a round stays on one channel version), not by forcing the old diff. If upstream changed or
  fixed the window logic, the way the status handler adopts a version in `handle_upgrade.go`, or how a
  channel is resolved in `plan.go`, stop and ask the owner whether that patch is
  still needed. A deleted workflow that upstream edited resolves with `git rm`. Take upstream's
  side for everything the fork does not own (see the repo map), including `go.mod`, `go.sum` and
  `charts/system-upgrade-controller/`. Nothing upstream should touch `charts/glueops-system-upgrade-controller/`.
- e. Re-review `.github/workflows`: delete any workflow the merge brought back or added; only
  `test.yml`, `image.yml`, `dev-image.yml` and `cleanup.yml` may exist (CI checks this). Workflows on the fork's
  `master` branch are disabled in the repository's Actions settings; if upstream added one, disable it
  there too (`gh workflow disable <file> --repo GlueOps/system-upgrade-controller`). Never push upstream's tags or `master` to the fork.
- f. Set `UPSTREAM_TAG := $NEW` in `GNUmakefile`. Check `git merge-base --is-ancestor "$NEW" HEAD`
  succeeds and `git diff "$NEW" -- go.mod go.sum charts/system-upgrade-controller` is empty. Run
  `make fork-check` and `make e2e-k3d`. If the chart check reports a difference from upstream's
  manifests, upstream changed `manifests/`: port each `-` line into the fork's chart. If it reports
  that the CRD differs, run `scripts/chart crd`. Also compare
  upstream's settings (`manifests/system-upgrade-controller.yaml`) with `config` in the chart's
  `values.yaml`.
- g. Open the PR with `git push origin "resync/$NEW"` and
  `gh pr create --repo GlueOps/system-upgrade-controller --base main --head "resync/$NEW" --title "chore: resync with upstream $NEW" --body "..."`.
  Always pass `--repo`: in a clone with an `upstream` remote, plain `gh` targets rancher's repo. Merge it with
  **"Create a merge commit"**. A squash or rebase merge drops upstream's history, the new tag is then
  not an ancestor of `main`, and the image workflow rejects the release.
- h. Cut `$NEW-glueops.1` from `main` as in "CI and release" above, and confirm the anonymous pull.

Resync report checklist:

```
- [ ] New upstream tag: ...   Previous: ...
- [ ] Merged the release tag (not master) into main by PR, with a merge commit
- [ ] Patch conflicts: none / re-applied by intent (describe)
- [ ] Upstream window, version-adoption and channel logic unchanged (all four regression workers still pass)
- [ ] go.mod, go.sum and charts/system-upgrade-controller (if present) identical to the upstream tag
- [ ] Chart check passes (default render equals upstream's manifests)
- [ ] README "What is different" table: upstream version in its header and each upstream cell still true
- [ ] .github/workflows holds only test.yml, image.yml, dev-image.yml and cleanup.yml; new upstream workflows disabled on master
- [ ] UPSTREAM_TAG updated in GNUmakefile
- [ ] make fork-check and make e2e-k3d pass (paste the summary table; note any known-flake re-run)
- [ ] Tag <tag>-glueops.1 pushed from main; image workflow green; digest: ...
- [ ] Anonymous pull works for the image and for the chart
- [ ] GitHub Release created, with what to check before upgrading at the top of its notes
```

## Decisions

- The days of a window are the days it opens on, always, with no setting (2026-12-30). An existing Plan with
  an overnight window on some days of the week opens at other hours than before; one that lists every day
  does not change.
- Everything lands on `main` by PR; upstream comes in by merging a release tag, never by rebase.
- The Waiting event text is upstream's and stays, although it also appears mid-rollout.
- The `rounds` specs set `SYSTEM_UPGRADE_PLAN_POLLING_INTERVAL` to 61 seconds on their controller (it
  ignores a minute or less), so
  they do not wait 15 minutes each time the channel is asked. The owner agreed to this one exception
  (2026-12-01); windows, Jobs and every other wait stay on real time and default settings.
- The round rule is always on for Plans with a channel, with no setting. An abandoned round with no
  newer version in the channel stays stopped until one appears or the annotation is removed. A newly
  adopted version is noticed at the next poll, up to 15 minutes after the round completes.
- Deleting the newest release of a channel does not stop anything: clusters that adopted it carry on,
  and the release before it then counts as a new version and gets a round of its own. Stop with the
  pause annotation; move on with a newer release.
- A stopped Plan (paused or abandoned) keeps only nodes that are in progress. A node whose Job failed
  or is gone is not retried while it is stopped, and is selected like any other node afterwards.
- After a failed Job a newer channel version waits for a person, but the node itself is left alone
  only while its failed Job exists. A paused Plan whose only started node failed holds the newer
  version just as long: when the failed Job is deleted or its time to live removes it, nothing has
  started any more and the newer version is adopted. Once the Job's time to live has
  removed it, any write to the Plan, including the note that a release is being held, recreates the
  Job for the current version, as upstream does for any Plan change.
- Nothing alerts on a Plan that is paused, abandoned or otherwise not `Complete` for a long time: the
  controller has no metrics. The owner knows; an alert needs Plan conditions exported as metrics.
- The version hold is always on, with no setting. It does not make a round atomic: between nodes, when
  a Plan is Waiting or a Job has just been recreated, a pending `spec.version` or Secret is adopted and the nodes already
  done are upgraded again. With concurrency above 1 there is rarely such a gap, because free slots are
  filled with the current version while another node runs, so a hold usually lasts to the end of the
  round. A Job that neither finishes nor fails holds until its deadline, or for ever without one, until
  someone deletes it. It also does not cover
  other ways a running Job is replaced or killed: editing other Plan fields, disabling or relabelling
  its node, deleting the Plan, or a controller restart with changed settings.
- A Plan that goes to Waiting clears `status.applying`, so a version change while it waits cannot restart
  a finished node outside the window.
- The upstream manifest is deployed in e2e as a rollout check only; specs use the framework's controller.
- A Plan holding nodes back while others finish is re-checked every minute (needed for concurrency > 1).
- The `upstream` e2e worker runs on 1 server + 1 agent; every other worker on 1 server + 3 agents.
- Upstream's two known flakes are documented above and are not retried automatically or worked around.
- Case f runs on every CI run, not only at resync.
- Every pushed branch commit gets an untested `sha-<commit>` image; only `-glueops.<N>` tags are releases.
- `GNUmakefile` wraps upstream's `Makefile`, and upstream's sonobuoy `make e2e` is not used.
- Renovate is off (`.github/renovate.json`): dependency updates come from upstream releases.
- The chart is built from upstream's `manifests/`, not from Rancher's chart, and lives in its own
  directory: sharing `charts/system-upgrade-controller/` conflicts at every resync and lets Rancher's
  templates merge silently into ours (tested).
- The chart ships the Plan CRD in `crds/`, not as a template: the controller rewrites the CRD at every
  start, dropping Helm's keep annotation, so a templated CRD is deleted, with every Plan, by a
  `helm upgrade` that no longer renders it. For the same reason its annotations are not values; the one
  Argo CD needs (`Prune=false,Delete=false`) is built in.
- `SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS` (owner's request, 2026-12-07) is a controller setting, not a
  behaviour patch: it decides only who installs the Plan CRD. Not set, or anything but exactly `false`
  (it is a string, not a boolean: `0`, `False` or empty also mean upstream), the controller registers
  the CRD exactly as upstream, so the chart's default render stays upstream's. The chart drops the
  write verbs on exactly the same value.
  `false` is for GlueOps clusters, where the platform-crds bundle installs the CRD with server-side apply
  before Argo CD: upstream's full update at every start would drop the bundle's label and fight it for
  ownership. The controller then waits up to a minute for the CRD and fails to start without it, and the
  chart's ClusterRole drops `create`, `patch` and `update` on CRDs. GlueOps' values set it; its Argo CD
  Application sets `skipCrds: true`. No e2e worker covers it: the e2e framework deploys the controller
  with defaults. The controller checks only that the CRD is established, not that it matches the
  image's: a release that changes the Plan CRD must bump the platform-crds pin before or with the image,
  or the API server silently drops the new fields.
- In `extraObjects`, maps are rendered as written and only strings are templates, so content such as
  Prometheus' `{{ $labels.x }}` needs no escaping.
- GlueKube OS patching (scripts Secret, its role, alerts) is in the chart behind `osPatch.*`. GlueOps
  installs it in namespace `glueops-core-system-upgrade-controller`; it renders in any namespace (a chart
  user asked, 2026-12-02). The runbook the alerts point to (`OS-PATCHING.md`) and the example Plan
  (`examples/os-patch-plans.yaml`) are in the chart's directory; the Plan follows a release channel and
  is not installed by the chart. The owner's decisions of 2026-12-02, for a first rollout (nothing was
  deployed from the chart before):
  - **One Plan for all nodes**, `concurrency: 1`. The controller then keeps one node down at a time by
    itself, and a failed node keeps its turn; the earlier two Plans needed a Lease (`lock.sh`) for that,
    and control-plane nodes could be starved by workers. Nodes go in no particular order.
  - **A hard cap on the drain**, `DRAIN_CAP_HOURS` (24, per cluster), instead of waiting for Job pods:
    budgets and each pod's own grace period count until the cap (the drain is started again if it fails
    before that), then a 10 minute last call without budgets, then nothing more is waited for and the
    reboot ends what is left. Nothing is deleted with a grace period of 0: measured on a real cluster,
    that removes a pod's record while its process still runs (its `deletionTimestamp` is the delete
    time plus the grace period, so `skipWaitForDeleteTimeout` does not pass it over), and a StatefulSet
    would start a second copy. All of it is in `prepare.sh`; the Plan only cordons (`cordon: true`), because the controller's own drain
    step would also run for a node that is already patched and empty it without notice. The controller's drain settings alone
    cannot do this: `drain.gracePeriod` lengthens short grace periods, `skipWaitForDeleteTimeout` does
    not cut a wait that has begun, and a second delete with a shorter grace period does not stop a
    container that is already shutting down (all tested on k3d).
  - **A full `apt-get dist-upgrade`**, with no security-only mode. `upgrade.sh` holds kubeadm, kubelet,
    kubectl, containerd.io and the Docker packages itself and stops if a hold fails. `cri-tools` and
    `kubernetes-cni` are not held: within a pkgs.k8s.io minor repository they only get small bumps, and
    kubeadm's own instructions do not hold them either.
  - **Always reboot** a patched node, changed or not: simpler and surer than deciding from package lists.
  - **`ignoreUpdates: true`** on the scripts Secret: only a release starts a round.
  - **The scripts do not check the Plan's window.** The owner's rule: the window decides when a node
    starts, and a node the controller has started finishes, whatever the hour. That includes a node
    whose Job is retried or recreated, even one that failed before it was drained: left alone, it
    comes back at the next change to the Plan. A second window check in the scripts (the original
    `window.sh`) was removed, restored and removed again on 2026-12-02; do not bring it back without
    the owner.
  - **The drain cap belongs to the round, not to an attempt**: `prepare.sh` notes on the node when the
    drain began, and a later attempt goes on from there while the node is still cordoned.
  - **etcd is checked again after the drain**, because a drain of up to the cap makes the first check
    old; unhealthy for 2 hours then fails that attempt with the node cordoned.
  - Tested: the scripts against stubs in CI (`test/os-patch/`, 162 assertions), and on 2026-12-02 on
    throwaway kubeadm clusters (Hetzner, Ubuntu 24.04, Kubernetes 1.35, stacked etcd; three with 3
    control planes each, one with a single control plane): the etcd gate with real certificates;
    workers and control-plane nodes patched and
    rebooted (19 packages upgraded, the Kubernetes packages held by the script); a one-hour cap with
    a budget that allowed nothing, a pod ignoring SIGTERM and a Job pod with a 2h grace period; a
    patch pod deleted mid-drain; a closed window; a control plane NotReady and the runbook's retry; a
    worker rigged to come back with a broken network plugin (the round stopped); a StatefulSet pod
    still shutting down after the last call (one copy throughout); a chart upgrade with changed
    scripts (no round); two releases (a round each, the one published mid-round waited); a patched
    node picked up again (no drain, no reboot); a state directory with no room for the done marker
    (the Job failed with the node cordoned, not labelled and not rebooted, and the runbook's retry
    finished it once space was freed); `apt-get` and `dpkg` killed while configuring (19 packages
    left unconfigured: that pod used up its tries and failed, the Job's next pod repaired the
    node with `dpkg --configure -a`, patched and rebooted it). The last full round ran the final
    chart and the example Plan as shipped. Not tested live: a real 24h drain, GlueKube's own node
    images, and the alerts in a real Prometheus.
- When `apt-get update` cannot reach a repository, the Job fails after its retries and the node stays
  cordoned until a person recovers it. The owner accepts this (2026-12-02).
- Test builds (`sha-*` images, `0.0.0-sha-*` charts) are deleted after 5 days by `cleanup.yml`, using
  dataaxiom/ghcr-cleanup-action pinned by commit. Do not widen its tag patterns: releases must never match.
- Every pushed branch commit also gets an untested chart, version `0.0.0-sha-<full commit>`, which
  installs that commit's image. The `0.0.0-` prefix keeps it below every release.
- A tag ruleset on `v*-glueops.*` (restrict creation, block update and deletion) is recommended but not
  applied. Production should pin the image by digest.
