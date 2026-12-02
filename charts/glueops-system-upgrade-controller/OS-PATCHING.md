# GlueKube OS patching

Ubuntu OS patching for GlueKube clusters, run inside the cluster by the
[GlueOps fork](../../README.md#glueops-fork) of system-upgrade-controller.

Nodes go one at a time, and only while etcd and every control plane are healthy. A node is drained,
and on a worker the drain honours PodDisruptionBudgets and each pod's own grace period up to a hard
cap (24h in the example), then empties the node regardless (see [Long-running workloads](#long-running-workloads)). Then apt runs on the host, and the node reboots whenever apt changed anything. The example
Plans run a full `apt-get dist-upgrade` (`PATCH_MODE=full`) and keep the Kubernetes and container
runtime packages out of it with `HOLD_PACKAGES`; `PATCH_MODE=security` limits a round to Ubuntu's
security updates.

- No node starts outside the Plan's `window` (see [The window](#the-window)).
- Only one node is down at a time across **both** Plans (see [One node at a time](#one-node-at-a-time)).
- A round, once a node has started on it, finishes before the next one begins.

`NS=glueops-core-system-upgrade-controller` in the commands below; use your own if the chart is
installed in another namespace.

## What is where

| Path | What | Applied by |
|---|---|---|
| this chart, with [examples/os-patch-values.yaml](examples/os-patch-values.yaml) | The controller, the `os-patch-scripts` Secret built from [files/os-patch](files/os-patch), the roles the scripts need, and the alerts. The same for every cluster. | Argo CD or Helm, see the [chart README](README.md) |
| [examples/os-patch-plans.yaml](examples/os-patch-plans.yaml) | The two Plans (control-plane nodes and workers) with a cluster's settings: channel, patch mode, holds, window, the cap on how long a pod may take to shut down. | `kubectl apply`, per cluster |
| the release channel | A public GitHub repository. Each Plan's `spec.channel` is its `releases/latest` link, and a release there starts a round. | whoever publishes releases |

**Whoever can publish a release in the channel repository can make every cluster that follows it
drain and reboot its nodes.** Keep write access to it to the few people who start rounds, and give no
workflow or token `contents: write` there unless it is meant to start rounds. Branch protection does
not cover releases. The controller sends the cluster's ID and its current version with each request,
which GitHub sees.

## Install

1. Create the channel repository's first release **before** any Plan points at it. Until a release
   exists a Plan does nothing and reports `ResolveFailed`.
2. Install the chart with `examples/os-patch-values.yaml` (see the [chart README](README.md)).
3. Copy `examples/os-patch-plans.yaml`, edit the fields marked "cluster" (the channel is there twice,
   once per Plan), and `kubectl apply -f` it. In a namespace other than
   `glueops-core-system-upgrade-controller`, also change both Plans' `namespace`. The first round starts at the Plans' next window, or
   within seconds if a window is open.

A cluster that already has these Plans with a fixed `spec.version` is patched again when they switch
to a channel, unless the channel's newest release has exactly that version as its tag.

## When a Job fails

A Job fails when a step keeps failing (`SYSTEM_UPGRADE_JOB_BACKOFF_LIMIT`, 3 in the example values), for example a
control-plane node's drain that runs out of `drain.timeout` each time, or when it hits `jobActiveDeadlineSecs`. Then:

- the node **stays cordoned** (a node that failed in `prepare`, before its drain, was never cordoned),
- the Plan **stops**: no other node of that Plan is patched until this one is dealt with,
- if it failed after taking the lock (drain or upgrade), **the other Plan stops too**,
- a newer release **waits**: the round is not complete,
- the node is **not retried** while the failed Job exists, unless the scripts change. The Job and
  its pod logs are kept for 7 days; after that the alert clears by itself and the node is retried at the next change to the Plan.

If the other Plan has stopped too, its Job's `prepare` log says it is waiting for the lock.

Alerts: `OSPatchJobFailed` and `OSPatchNodeCordonedTooLong` (`osPatch.prometheusRule.enabled`).
Nothing alerts on a Plan that is paused, abandoned or simply not finishing: look at the Plans when a
round seems late.

1. **Find it and read the logs.** The steps are the init containers `prepare` and `drain`, then
   the `upgrade` container (the apt script).
   ```sh
   kubectl -n $NS get jobs
   kubectl -n $NS logs job/<job> --all-containers --prefix
   ```
   Usual causes: on a control-plane node, a pod that is still there when `drain.timeout` runs out
   (the `drain` log ends with a timeout error), a window `window.sh` can't read,
   such as a 12h time or an unknown time zone (`prepare`), too little time left before the Job
   deadline (`prepare`, raise `jobActiveDeadlineSecs`), a PodDisruptionBudget blocking the drain of a control-plane node
   (`drain`), etcd or a control plane unhealthy (`prepare`), apt or the
   network failing (`upgrade`). On the node, `/var/log/apt/` and `/var/log/dpkg.log` (and `/var/log/unattended-upgrades/` with `PATCH_MODE=security`).
2. **Fix the cause**, then choose one:
   - **Retry the node:** `kubectl -n $NS delete job <job>`, then
     `kubectl -n $NS rollout restart deploy/system-upgrade-controller`. The Job is recreated within
     seconds, even outside the window, and then waits in `prepare` for the window. (On a Plan that
     was paused or abandoned since the failure, it is recreated at the next window instead.)
   - **Skip this node for now:** `kubectl label node <node> gluekube.io/os-patch=disabled`,
     `kubectl uncordon <node>`, and `kubectl -n $NS delete job <job>`. The Plan moves on to its next
     node, the uncordon frees the lock for the other Plan, and deleting the Job stops the alert and
     lets the node be patched once the label is removed.
   - **Give up this round and go to a newer release:** publish one if the channel has none newer
     than the Plan's version. Then set `abandon-round` on the Plan (see
     [above](#pause-a-plan-or-abandon-a-round)), `kubectl uncordon <node>` to free the lock, and
     `kubectl -n $NS delete job <job>` so the alert stops. The node is patched again in the new
     round.
3. Check the node ends up uncordoned and labelled `plan.upgrade.cattle.io/<plan>=<hash>`.

**A node that does not come back from its reboot** fails nothing: its Job neither finishes nor fails,
it keeps the lock, both Plans stop, and no alert fires for 2 days (`osPatch.prometheusRule.cordonedFor`). Repair the node, or delete the
Node object, which frees the lock and removes the Job.

## Day to day

- **Start a round:** publish a release in the channel repository. The tag is only a name for the
  round: the scripts install whatever updates are current when they run on each node. Every cluster
  that follows the channel notices within 15 minutes and starts at its next window.
- **A release published while a round is running** waits until that round is complete on the cluster.
  Of several published meanwhile, only the newest gets a round.
- **Stop a round:** [pause](#pause-a-plan-or-abandon-a-round) both Plans on each cluster. A release
  is only a signal, so publishing a newer one does not undo anything: a cluster that has not started
  a node runs one round instead of two, and a cluster that has started finishes its round first.
- **Never delete a release** to stop a round: clusters carry on, and the release before it then gets
  a round of its own.
- **A round also starts** when the scripts Secret changes (a chart version with changed scripts) or
  `serviceAccountName` changes. Such a change waits at least for the node that is being patched, and
  can wait until the round is done.
- **Change the window:** just edit it. It does not touch a running Job, and a node that is already
  waiting picks it up.
- **Change another Plan setting** (`PATCH_MODE`, `HOLD_PACKAGES`, drain, ...): it applies to nodes
  patched from then on; nodes already done keep what they got. Editing these fields, or deleting the
  Plan, while one of its Jobs runs makes the controller delete and recreate the Job, killing its pod.
  That is harmless while the pod is still waiting in `prepare`, and dangerous in the middle of apt. So either check what the Job is doing first
  (`kubectl -n $NS logs job/<job> --all-containers --prefix --tail=20`), or pause the Plan, wait
  until `APPLYING` is empty, edit, and take the pause off. A node whose drain is waiting for a
  pod to shut down counts as in progress, and so does one waiting in `prepare` for the lock or the next window, so that can take days:
  ```sh
  kubectl -n $NS get plans -o custom-columns=NAME:.metadata.name,APPLYING:.status.applying
  ```
- **Skip a node:** `kubectl label node <node> gluekube.io/os-patch=disabled`. Remove the label to
  include it again: it is then patched at the Plan's next window. If the node is in `APPLYING`, the
  label does not stop its Job, which would carry on and drain the node later. While the Job is still
  waiting in `prepare`, delete it (`kubectl -n $NS delete job <job>`) and then `kubectl uncordon
  <node>`. Once it is draining or patching, let it finish.
- **See where a Plan is:**
  ```sh
  kubectl -n $NS get plan <plan> -o jsonpath='{.status.latestVersion}{"\n"}{.status.applying}{"\n"}{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
  ```

## Pause a Plan or abandon a round

With both, a node that is being patched finishes first; neither stops that node.

```sh
# stop starting nodes, and start again
kubectl -n $NS annotate plan <plan> glueops.upgrade.cattle.io/pause=true
kubectl -n $NS annotate plan <plan> glueops.upgrade.cattle.io/pause-
# drop the rest of this round and move on to the channel's newest release
kubectl -n $NS annotate plan <plan> --overwrite glueops.upgrade.cattle.io/abandon-round="$(
  kubectl -n $NS get plan <plan> -o jsonpath='{.status.latestVersion}')"
```

Do it on both Plans. A pause waits for the node in progress, and a node whose drain is waiting for
a pod to shut down is in progress. Abandon only when the channel has a newer release than the Plan's
version: without one the Plan stays stopped, with nothing patched and no alert. Abandoning takes
effect up to 15 minutes later, and the new round then covers every node, the ones already done
included. If the Plans are managed from Git, put the annotation
there. The [fork's README](../../README.md#glueops-fork) has the details and the limits.

## The window

```yaml
window:
  days: ["monday", "wednesday"]   # any of these days (OR), with the same hours each day
  startTime: "09:00"              # HH:MM; startTime > endTime runs over midnight
  endTime: "15:00"
  timeZone: "UTC"                 # an IANA name, e.g. Europe/Paris
```

The controller starts no node outside the window. A node can then wait for etcd or for the lock,
so the prepare script (`check-etcd.sh`, with `window.sh`) checks the window again right before the
drain:

- Every node waits for the window, then for etcd, then for the lock. If those waits outlast the
  window, it waits for the next one and checks etcd again.
- A node that has started draining or patching carries on when the window closes. The window
  decides when a drain may **start**: a drain that waits hours for a pod to shut down patches and
  reboots the node whenever that pod is done, which can be outside the window.
- The run after the reboot doesn't wait (`done-*` marker): the node is uncordoned at once.

A round can take several windows. Keep each Plan's `jobActiveDeadlineSecs` above the longest wait
(see the comments in `examples/os-patch-plans.yaml`). The scripts read the window from the Plan on
every check, so an edit applies to a node already waiting. The time zone comes from the node's
`/usr/share/zoneinfo`; an unknown one fails the Job instead of falling back to UTC.

## Long-running workloads

Nothing waits for a workload to finish before a worker's drain starts. The drain itself is patient,
up to a hard cap that is set per cluster: `DRAIN_CAP_HOURS` in the workers Plan's `prepare.envs`, 24h in
the example. It has three stages; the first two are a few lines of shell in the Plan's `prepare`,
after `check-etcd.sh`, and the third is the Plan's `drain`.

1. **For `DRAIN_CAP_HOURS`: a normal drain**, started again if it fails early. PodDisruptionBudgets are honoured, so replicas leave as
   their replacements become ready. Each evicted pod gets `SIGTERM` and its own
   `terminationGracePeriodSeconds`. A node with nothing slow on it is done in minutes.
2. **At the cap: a last call** of `DRAIN_LAST_CALL` (10m). Budgets no longer count. A pod a budget
   was still protecting gets `SIGTERM` now and its own grace period, at most the last call.
3. **Then nothing is waited for.** The Plan's `drain` step passes over pods that are already
   shutting down and removes anything else at once, and apt runs.

So a budget, or a long grace period, protects a workload for `DRAIN_CAP_HOURS` and no longer.

- **To change the cap**, change `DRAIN_CAP_HOURS` and the settings that follow it: the workers Plan's
  `DISRUPTION_BUDGET_MINUTES`, both Plans' `jobActiveDeadlineSecs` (the comments in
  `examples/os-patch-plans.yaml` give the sums), and the chart value
  `osPatch.prometheusRule.cordonedFor`, which must stay above the cap + 3h.
- **A Job that should not be restarted elsewhere needs `podReplacementPolicy: Failed`.** Without
  it Kubernetes creates a replacement pod as soon as the old one starts shutting down and counts
  the old one as failed, even when it then finishes cleanly. With it, a pod that exits 0 before the
  cap completes its Job; one cut off at the cap counts as failed.
- **A pod that exits on `SIGTERM` straight away** is not protected by its grace period.
- **A pod cut off at the cap is not killed at that moment.** The patch goes ahead under it, and it
  ends when it finishes, when its own grace period is over, or at the reboot, whichever comes
  first. When apt changes nothing there is no reboot, and the node goes back into service with
  that pod still shutting down on it.
- **Control-plane nodes** are drained by the controller's plain drain step: budgets honoured, each
  pod's own grace period, and a 30m `drain.timeout` that fails the Job when it runs out.
- **If a worker's Job fails in `prepare` during the drain** (the pod is evicted or the node goes
  away), the next attempt starts from the top, and waits for the window with the node cordoned and
  the lock held: both Plans stop, and `OSPatchNodeCordonedTooLong` is the first alert.

The Secret still carries `wait-for-jobs.sh`. The example Plans do not use it, and removing it would
start a patch round.

## One node at a time

`exclusive: true` only keeps two Jobs off the same node, and `concurrency: 1` counts each Plan's own
nodes: on their own, a control-plane node and a worker can be drained and rebooted together. So right
before its drain, every node takes the Lease `os-patch-lock` in the controller's namespace
(`lock.sh`), and the other Plan's next node waits for it.

- The holder releases it on the run after its reboot. Otherwise the lock is free once the holder
  node carries its Plan's done label, or is no longer cordoned.
- A node whose Job failed stays cordoned and keeps the lock: nothing else is touched until someone
  looks (see [When a Job fails](#when-a-job-fails)).
- Who holds it: `kubectl -n $NS get lease os-patch-lock -o yaml`.

A drain that waits for a pod to shut down holds the lock for that long, so no other node of either
Plan starts meanwhile. With short windows and pods that take long to shut down, expect about one
such node per window.

Before the drain, the prepare script also checks that the Job has at least
`DISRUPTION_BUDGET_MINUTES` (180 by default; the workers Plan sets what its capped drain needs) left before
its `jobActiveDeadlineSecs`. If not, it fails before
touching the node, rather than being killed in the middle of apt.

## Rolling out changes

- **A new chart version:** pin each cluster's chart version and move clusters one at a time, between
  rounds. A version that changes a script starts a round on every node of a cluster that upgrades
  to it (see the [chart README](README.md#gluekube-os-patching)).
- **Controller settings** (`config` in the values): the chart restarts the controller when they
  change. Do it between Jobs.
- **Keep `SYSTEM_UPGRADE_JOB_ACTIVE_DEADLINE_SECONDS_MAX` at `0`:** the Plans need days (9d in
  the examples), see [The window](#the-window).
- **Uninstall:** see the [chart README](README.md#gluekube-os-patching).

## Why is nothing happening?

```sh
kubectl -n $NS get plan <plan> -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}'
kubectl -n $NS get events --field-selector involvedObject.name=<plan>
kubectl get nodes -L plan.upgrade.cattle.io/<plan>     # nodes done carry the Plan's status.latestHash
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
