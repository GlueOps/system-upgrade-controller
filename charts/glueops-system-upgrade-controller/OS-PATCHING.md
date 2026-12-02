# GlueKube OS patching

Ubuntu OS patching for GlueKube clusters (kubeadm, etcd on the control-plane nodes), run inside the
cluster by the [GlueOps fork](../../README.md#glueops-fork) of system-upgrade-controller.

One Plan, `os-patch`, takes every node in turn, control-plane nodes and workers alike:

1. **Gate.** The window is open, etcd and every control plane are healthy, and the Job has enough
   time left.
2. **Drain**, with a hard cap (24h in the example): until the cap, PodDisruptionBudgets and each
   pod's own grace period are honoured; after it the node is emptied regardless (see
   [Long-running workloads](#long-running-workloads)).
3. **Patch.** A full `apt-get dist-upgrade` on the host. Kubernetes and the container runtime are
   held back.
4. **Reboot**, always. When the node is back it is uncordoned, and the next node starts.

- No node starts outside the Plan's `window` (see [The window](#the-window)).
- Only one node is down at a time (see [One node at a time](#one-node-at-a-time)).
- A round, once a node has started on it, finishes before the next one begins.
- A round starts when a release is published, and for no other reason in day-to-day use.

`NS=glueops-core-system-upgrade-controller` in the commands below; use your own if the chart is
installed in another namespace.

## What is where

| Path | What | Applied by |
|---|---|---|
| this chart, with [examples/os-patch-values.yaml](examples/os-patch-values.yaml) | The controller, the `os-patch-scripts` Secret built from [files/os-patch](files/os-patch), the role the scripts need, and the alerts. The same for every cluster. | Argo CD or Helm, see the [chart README](README.md) |
| [examples/os-patch-plans.yaml](examples/os-patch-plans.yaml) | The Plan with a cluster's settings: channel, window, the drain cap, patch mode, extra holds. | `kubectl apply`, per cluster |
| the release channel | A public GitHub repository. The Plan's `spec.channel` is its `releases/latest` link, and a release there starts a round. | whoever publishes releases |

The scripts, in the order a node runs them:

| Script | Step | What it does |
|---|---|---|
| `prepare.sh` | `prepare` | Runs the gate, then the capped drain. |
| `check-etcd.sh` | `prepare` | The gate: window (`window.sh`), control-plane nodes Ready, every etcd member healthy and as many voting members as control-plane nodes, time left before the Job's deadline. |
| `upgrade.sh` | `upgrade` | Holds, apt, the marker file, the reboot. |

**Whoever can publish a release in the channel repository can make every cluster that follows it
drain and reboot its nodes.** Keep write access to it to the few people who start rounds, and give no
workflow or token `contents: write` there unless it is meant to start rounds. Branch protection does
not cover releases. The controller sends the cluster's ID and its current version with each request,
which GitHub sees.

## Install

1. Create the channel repository's first release **before** the Plan points at it. Until a release
   exists the Plan does nothing and reports `ResolveFailed`.
2. Install the chart with `examples/os-patch-values.yaml` (see the [chart README](README.md)).
3. Copy `examples/os-patch-plans.yaml`, edit the fields marked "cluster", and `kubectl apply -f`
   it. In a namespace other than `glueops-core-system-upgrade-controller`, also change the Plan's
   `namespace`. The first round starts at the Plan's next window, or within seconds if a window is
   open.

Nodes are taken in no particular order, so a control-plane node can be the first. For a cluster's
first rounds, label the nodes you want kept out (`gluekube.io/os-patch=disabled`) and take the
label off as confidence grows.

**A cluster that still has the two Plans of GlueOps' earlier deployment**
(`ubuntu-upgrade-masters`, `ubuntu-upgrade-workers`): wait until both are `Complete`, delete them,
then move to the chart and apply `os-patch`. Not the other way round: the old workers Plan runs a
script this chart no longer has, and nothing keeps an old Plan and the new one from patching two
nodes at once. The new Plan is a new name, so it patches every node once at its next window.

## When a Job fails

A Job fails when a step keeps failing (`SYSTEM_UPGRADE_JOB_BACKOFF_LIMIT`, 3 in the example values)
or when it hits `jobActiveDeadlineSecs`. Then:

- the node **stays cordoned** if it failed after its drain began (the log of `prepare` says
  "draining"); one that failed at the gate was never cordoned,
- the Plan **stops**: the failed node keeps its turn, and no other node is patched until it is
  dealt with,
- a newer release **waits**: the round is not complete,
- the node is **not retried** while the failed Job exists. The Job and its pod logs are kept for 7
  days; after that the alert clears by itself and the node is retried at the next change to the
  Plan.

Alerts: `OSPatchJobFailed` and `OSPatchNodeCordonedTooLong` (`osPatch.prometheusRule.enabled`).
Nothing alerts on a Plan that is paused, abandoned or simply not finishing: look at the Plan when a
round seems late.

1. **Find it and read the logs.** The steps are the init containers `prepare` and `drain`, then
   the `upgrade` container.
   ```sh
   kubectl -n $NS get jobs
   kubectl -n $NS logs job/<job> --all-containers --prefix
   ```
   Usual causes, by step:
   - `prepare`, at the gate: etcd or a control plane unhealthy for 2 hours; "etcd has N voting
     members for M control-plane nodes" (a member was removed and not re-joined, a stale member is
     left from a replaced node, or a control-plane node is being replaced right now); a window
     `window.sh` can't read, such as a 12h time or an unknown time zone; too little time left
     before the Job deadline (raise `jobActiveDeadlineSecs`).
   - `drain`: a pod that cannot be removed at all, for example one with a finalizer nothing
     clears.
   - `upgrade`: a package hold that could not be set, apt or the network failing, a repository
     that cannot be reached, a package that does not configure. On the node: `/var/log/apt/` and
     `/var/log/dpkg.log` (and `/var/log/unattended-upgrades/` with `PATCH_MODE=security`).
2. **Fix the cause**, then choose one:
   - **Retry the node:** `kubectl -n $NS delete job <job>`, then
     `kubectl -n $NS rollout restart deploy/system-upgrade-controller`. The Job is recreated within
     seconds, even outside the window, and then waits in `prepare` for the window. (On a Plan that
     was paused or abandoned since the failure, it is recreated at the next window instead.)
   - **Skip this node for now:** `kubectl label node <node> gluekube.io/os-patch=disabled`,
     `kubectl uncordon <node>`, and `kubectl -n $NS delete job <job>`. The Plan moves on to its next
     node, and deleting the Job stops the alert and lets the node be patched once the label is
     removed.
   - **Give up this round and go to a newer release:** publish one if the channel has none newer
     than the Plan's version. Then set `abandon-round` on the Plan (see
     [below](#pause-the-plan-or-abandon-a-round)), `kubectl uncordon <node>`, and
     `kubectl -n $NS delete job <job>` so the alert stops. The node is patched again in the new
     round.
3. Check the node ends up uncordoned and labelled `plan.upgrade.cattle.io/os-patch=<hash>`.

**A node that does not come back from its reboot** fails nothing: its Job neither finishes nor
fails, the Plan stops, and the first alert is `OSPatchNodeCordonedTooLong` after 2 days
(`osPatch.prometheusRule.cordonedFor`). Repair the node, or delete the Node object, which removes
the Job.

**A Job whose pod is lost during the drain** (evicted, or its node goes away) starts again from the
gate, which waits for the window: until then the node stays cordoned and the Plan is stopped, with
the Job still active. The same alert is the first signal.

## Day to day

- **Start a round:** publish a release in the channel repository. The tag is only a name for the
  round: the scripts install whatever updates are current when they run on each node. Every cluster
  that follows the channel notices within 15 minutes and starts at its next window. Every node is
  drained and rebooted in every round, whether or not it had updates.
- **A release published while a round is running** waits until that round is complete on the cluster.
  Of several published meanwhile, only the newest gets a round.
- **Stop a round:** [pause](#pause-the-plan-or-abandon-a-round) the Plan on each cluster. A release
  is only a signal, so publishing a newer one does not undo anything: a cluster that has not started
  a node runs one round instead of two, and a cluster that has started finishes its round first.
- **Never delete a release** to stop a round: clusters carry on, and the release before it then gets
  a round of its own.
- **A new chart version does not start a round**, changed scripts or not: the Plan mounts the
  scripts with `ignoreUpdates`. The next round runs the new scripts. A changed `spec.version` or
  `serviceAccountName` does start one.
- **Change the window:** just edit it. It does not touch a running Job, and a node that is already
  waiting picks it up.
- **Change another Plan setting** (the drain cap, `PATCH_MODE`, `HOLD_PACKAGES`, ...): it applies to
  nodes patched from then on; nodes already done keep what they got. Editing these fields, or
  deleting the Plan, while its Job runs makes the controller delete and recreate the Job, killing
  its pod. That is harmless while the pod is still waiting at the gate, restarts the cap for a node
  that is draining, and is dangerous in the middle of apt. So either check what the Job is doing
  first (`kubectl -n $NS logs job/<job> --all-containers --prefix --tail=20`), or pause the Plan,
  wait until `APPLYING` is empty, edit, and take the pause off. A node that is draining, or waiting
  at the gate for the next window, counts as in progress, so that can take days:
  ```sh
  kubectl -n $NS get plans -o custom-columns=NAME:.metadata.name,APPLYING:.status.applying
  ```
- **Skip a node:** `kubectl label node <node> gluekube.io/os-patch=disabled`. Remove the label to
  include it again: it is then patched at the Plan's next window. If the node is in `APPLYING`, the
  label does not stop its Job, which would carry on and drain the node later. While the Job is still
  waiting at the gate, delete it (`kubectl -n $NS delete job <job>`). Once it is draining or
  patching, let it finish.
- **See where the Plan is:**
  ```sh
  kubectl -n $NS get plan os-patch -o jsonpath='{.status.latestVersion}{"\n"}{.status.applying}{"\n"}{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
  ```

## Pause the Plan or abandon a round

With both, a node that is being patched finishes first; neither stops that node.

```sh
# stop starting nodes, and start again
kubectl -n $NS annotate plan os-patch glueops.upgrade.cattle.io/pause=true
kubectl -n $NS annotate plan os-patch glueops.upgrade.cattle.io/pause-
# drop the rest of this round and move on to the channel's newest release
kubectl -n $NS annotate plan os-patch --overwrite glueops.upgrade.cattle.io/abandon-round="$(
  kubectl -n $NS get plan os-patch -o jsonpath='{.status.latestVersion}')"
```

A pause waits for the node in progress, and a node that is draining is in progress. **Before taking
a pause off, deal with a node whose Job failed** (retry it, or skip it and uncordon it): a paused
Plan lets go of a failed node, and would otherwise start the next node while that one is still
cordoned. Abandon only when the channel has a newer release than the Plan's version: without one
the Plan stays stopped, with nothing patched and no alert. Abandoning takes effect up to 15 minutes
later, and the new round then covers every node, the ones already done included. If the Plan is
managed from Git, put the annotation there. The [fork's README](../../README.md#glueops-fork) has
the details and the limits.

## The window

```yaml
window:
  days: ["monday", "wednesday", "friday"]   # any of these days (OR), with the same hours each day
  startTime: "09:00"                        # HH:MM; startTime > endTime runs over midnight
  endTime: "15:00"
  timeZone: "UTC"                           # an IANA name, e.g. Europe/Paris
```

The controller starts no node outside the window. A node can then wait up to 2 hours for etcd, so
the gate (`check-etcd.sh`, with `window.sh`) checks the window again right before the drain: if the
wait outlasted the window, the node waits for the next one and checks etcd again.

- The window decides when a drain may **start**. A node that has started draining or patching
  carries on when the window closes, so a drain that waits hours for a pod to shut down patches and
  reboots the node whenever that pod is done, which can be outside the window.
- The run after the reboot waits for nothing (the `done-*` marker): the node is uncordoned at once.

A round can take several windows. Keep `jobActiveDeadlineSecs` above the longest wait (see the
comments in `examples/os-patch-plans.yaml`). The scripts read the window from the Plan on every
check, so an edit applies to a node already waiting. The time zone comes from the node's
`/usr/share/zoneinfo`; an unknown one fails the Job instead of falling back to UTC.

## Long-running workloads

Nothing waits for a workload to finish before a node's drain starts. The drain itself is patient,
up to a hard cap that is set per cluster: `DRAIN_CAP_HOURS` in the Plan's `prepare.envs`, 24 in the
example. It has three stages; the first two are in `prepare.sh` and the third is the Plan's `drain`.

1. **For `DRAIN_CAP_HOURS`: a normal drain**, started again if it fails early. PodDisruptionBudgets
   are honoured, so replicas leave as their replacements become ready. Each evicted pod gets
   `SIGTERM` and its own `terminationGracePeriodSeconds`. A node with nothing slow on it is done in
   minutes.
2. **At the cap: a last call** of `DRAIN_LAST_CALL` (10m). Budgets no longer count. A pod a budget
   was still protecting gets `SIGTERM` now and its own grace period, at most the last call.
3. **Then nothing is waited for.** The Plan's `drain` step passes over pods that are already
   shutting down and removes anything else at once. apt runs, and the reboot ends whatever is still
   running.

So a budget, or a long grace period, protects a workload for `DRAIN_CAP_HOURS` and no longer.

- **To change the cap**, change `DRAIN_CAP_HOURS` and the settings that follow it:
  `DISRUPTION_BUDGET_MINUTES` and `jobActiveDeadlineSecs` (the comments in
  `examples/os-patch-plans.yaml` give the sums), and the chart value
  `osPatch.prometheusRule.cordonedFor`, which must stay above the cap + 3h.
- **A Job that should not be restarted elsewhere needs `podReplacementPolicy: Failed`.** Without
  it Kubernetes creates a replacement pod as soon as the old one starts shutting down and counts
  the old one as failed, even when it then finishes cleanly. With it, a pod that exits 0 before the
  cap completes its Job; one cut off at the cap counts as failed.
- **A pod that exits on `SIGTERM` straight away** is not protected by its grace period.
- **A pod cut off at the cap is not killed at that moment.** The patch goes ahead under it, and it
  ends when it finishes, when its own grace period is over, or at the reboot, whichever comes
  first.
- **A slow drain holds up the round**, since nodes go one at a time. With short windows and pods
  that take long to shut down, expect about one such node per window.
- **Control-plane nodes are drained the same way.** The static pods (etcd, the API server) are not
  touched by a drain; they go down with the reboot, which is why the gate insists on a full, healthy
  etcd first.

## Patching and the reboot

- **`PATCH_MODE=full`** (the example) is `apt-get dist-upgrade`: every pending update from every
  repository configured on the node. `PATCH_MODE=security` limits a round to Ubuntu's security
  updates, with `unattended-upgrade`.
- **Kubernetes and the container runtime are never upgraded by a round.** `upgrade.sh` holds
  kubeadm, kubelet, kubectl, containerd.io and the Docker packages before apt runs, and stops if a
  hold cannot be set. `HOLD_PACKAGES` in the Plan adds your own; a package dropped from it is
  released at the next round.
- **The host's own apt timers** can hold apt's locks for minutes. The script waits for them, up to
  10 tries a minute apart per step.
- **Every node is rebooted in every round**, changed or not: it is drained already, and nothing
  else guarantees that no process is left on an old kernel or library.
- **The marker.** Before the reboot the script writes `/var/lib/system-upgrade/done-os-patch-<hash>`
  on the node, with the boot it was written in. The Job's next pod finds it: after a reboot it
  reports success; in the same boot (the reboot failed) it reboots again.

## One node at a time

`concurrency: 1` on the one Plan is the whole mechanism: the controller starts a node only when no
other is in `status.applying`, and a node leaves that list when it is labelled done, which is after
it came back from its reboot and `postCompleteDelay` has passed.

- A node whose Job failed keeps its turn: nothing else is touched until someone looks (see
  [When a Job fails](#when-a-job-fails)).
- Do not add a second Plan for the same nodes with these scripts: two Plans do not know about each
  other and can take two nodes down together. `exclusive: true` only keeps two Jobs off the same
  node.

Before the drain, the gate also checks that the Job has at least `DISRUPTION_BUDGET_MINUTES` left
before its `jobActiveDeadlineSecs`. If not, it fails before touching the node, rather than being
killed in the middle of apt.

## Rolling out changes

- **A new chart version:** pin each cluster's chart version and move clusters one at a time. It
  starts no round; the scripts it brings are used from the next round on. Do it between rounds
  anyway: a node patched while the chart changes could run one step with the old scripts and the
  next with the new.
- **Controller settings** (`config` in the values): the chart restarts the controller when they
  change. Do it between Jobs.
- **Keep `SYSTEM_UPGRADE_JOB_ACTIVE_DEADLINE_SECONDS_MAX` at `0`:** the Plan needs days (9d in the
  example), see [The window](#the-window).
- **Uninstall:** see the [chart README](README.md#gluekube-os-patching).

## Why is nothing happening?

```sh
kubectl -n $NS get plan os-patch -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
kubectl -n $NS get events --field-selector involvedObject.name=os-patch
kubectl get nodes -L plan.upgrade.cattle.io/os-patch   # nodes done carry the Plan's status.latestHash
curl -sI <channel URL> | grep -i '^location'           # what the channel answers: .../releases/tag/<release>
```

| `Complete` reason | Meaning |
|---|---|
| `Complete` | Every node is on the Plan's version. Nothing happens until a new release. |
| `Waiting` | Nodes are left, and the window is closed. |
| `SyncJob` | A node is in progress: see `status.applying` and its Job. |
| `Paused`, `Abandoned` | Someone stopped the Plan with an annotation. |
| `JobFailed` | See [When a Job fails](#when-a-job-fails). |
| `NotReady` | The Plan has no version: look at `LatestResolved`. |

`LatestResolved` carries a message when a version is waiting (`Held` event) or when the channel did
not answer with a release (`ResolveFailed` event: wrong URL, or a repository without releases).

## Not supported

- etcd outside the cluster's control-plane nodes: the gate looks for the kubeadm etcd pods and
  fails without them.
- Operating systems other than Ubuntu with apt.
