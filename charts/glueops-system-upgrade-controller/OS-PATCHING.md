# GlueKube OS patching

Ubuntu OS patching for GlueKube clusters (kubeadm, etcd on the control-plane nodes), run inside the
cluster by the [GlueOps fork](../../README.md#glueops-fork) of system-upgrade-controller.

One Plan, `os-patch`, takes every node in turn, control-plane nodes and workers alike:

1. **Gate.** etcd and every control plane are healthy, and the Job has enough time left.
2. **Drain**, with a hard cap (24h in the example): until the cap, PodDisruptionBudgets and each
   pod's own grace period are honoured; after it the node is emptied regardless (see
   [Long-running workloads](#long-running-workloads)).
3. **Gate again**, since a long drain makes the first check old. Then **patch**: a full
   `apt-get dist-upgrade` on the host, with Kubernetes and the container runtime held back.
4. **Reboot**, always. When the node is back **and Ready** it is uncordoned, and the next node
   starts.

- No node starts outside the Plan's `window`; one that has started finishes (see
  [The window](#the-window)).
- Only one node is down at a time (see [One node at a time](#one-node-at-a-time)).
- A round, once a node has started on it, finishes before the next one begins.
- A round starts when a release is published, and for no other reason in day-to-day use.

`NS=glueops-core-system-upgrade-controller` in the commands below; use your own if the chart is
installed in another namespace.

## What is where

| Path | What | Applied by |
|---|---|---|
| this chart, with [examples/os-patch-values.yaml](examples/os-patch-values.yaml) | The controller, the `os-patch-scripts` Secret built from [files/os-patch](files/os-patch), the role the scripts need, and the alerts. The same for every cluster. | Argo CD or Helm, see the [chart README](README.md) |
| [examples/os-patch-plans.yaml](examples/os-patch-plans.yaml) | The Plan with a cluster's settings: channel, window, the drain cap, extra holds. | `kubectl apply`, per cluster |
| the release channel | A public GitHub repository. The Plan's `spec.channel` is its `releases/latest` link, and a release there starts a round. | whoever publishes releases |

The scripts, in the order a node runs them:

| Script | Step | What it does |
|---|---|---|
| `prepare.sh` | `prepare` | The gate (control-plane nodes Ready, every etcd member healthy and as many voting members as control-plane nodes, time left before the Job's deadline), the capped drain, then the etcd and control-plane check once more. |
| `upgrade.sh` | `upgrade` | Holds, `apt-get dist-upgrade`, the marker file, the reboot. |

**Whoever can change the `os-patch-scripts` Secret runs code as root on every node at the next
round**, and nothing announces the change: keep write access to the release's namespace as tight as
access to the nodes.

**Whoever can publish a release in the channel repository can make every cluster that follows it
drain and reboot its nodes.** Keep write access to it to the few people who start rounds, and give no
workflow or token `contents: write` there unless it is meant to start rounds. Branch protection does
not cover releases. The controller sends the cluster's ID and its current version with each request,
which GitHub sees.

## Install

1. Create the channel repository's first release **before** the Plan points at it. Until a release
   exists the Plan does nothing and reports `ResolveFailed`.
2. Install the chart with `examples/os-patch-values.yaml` (see the [chart README](README.md)).
3. Nodes are taken in no particular order, so a control-plane node can be the first. For a
   cluster's first rounds, label the nodes you want kept out **before** the Plan exists
   (`kubectl label node <node> gluekube.io/os-patch=disabled`), and take the label off as
   confidence grows (see [The first round on a cluster](#the-first-round-on-a-cluster)).
4. Copy `examples/os-patch-plans.yaml`, edit the fields marked "cluster", and `kubectl apply -f`
   it. In a namespace other than `glueops-core-system-upgrade-controller`, also change the Plan's
   `namespace`. The first round starts at the Plan's next window, or within seconds if a window is
   open.

**A cluster that still has the two Plans of GlueOps' earlier deployment**
(`ubuntu-upgrade-masters`, `ubuntu-upgrade-workers`): wait until both are `Complete`, delete them,
then move to the chart and apply `os-patch`. Not the other way round: both old Plans run scripts
this chart no longer has, and nothing keeps an old Plan and the new one from patching two
nodes at once. The new Plan is a new name, so it patches every node once at its next window.

## When a Job fails

A Job fails when a step keeps failing (`SYSTEM_UPGRADE_JOB_BACKOFF_LIMIT`, 3 in the example values)
or when it hits `jobActiveDeadlineSecs`. Then:

- the node **stays cordoned** if it failed after its drain began; one that only ever failed at the
  gate was never cordoned. `kubectl get node <node>` says which: the Job's log shows its last pod
  only,
- the Plan **stops**: the failed node keeps its turn, and no other node is patched until it is
  dealt with,
- a newer release **waits**: the round is not complete,
- the node is **not retried** while the failed Job exists. The Job and its pod logs are kept for 7
  days. **After that the alert clears by itself, and the next change to the Plan, for example the
  next release, starts the node again at whatever hour that is**: the controller still counts it
  as started. Deal with a failed Job before then, or pause the Plan.

Alerts: `OSPatchJobFailed` and `OSPatchNodeCordonedTooLong` (`osPatch.prometheusRule.enabled`).
Nothing alerts on a Plan that is paused, abandoned or simply not finishing: look at the Plan when a
round seems late.

1. **Find it and read the logs.** The steps are the init containers `prepare` (the gate and the
   whole drain) and `cordon`, then
   the `upgrade` container.
   ```sh
   kubectl -n $NS get jobs
   kubectl -n $NS logs job/<job> --all-containers --prefix
   ```
   Usual causes, by step:
   - `prepare`, at the gate or after the drain: etcd or a control plane unhealthy (each attempt
     waits 2 hours, so about 8 hours pass before the Job fails); "etcd has N voting members for M
     control-plane nodes" (a member was removed and not re-joined, a stale member is left from a
     replaced node, or a control-plane node is being replaced right now); too little time left
     before the Job deadline (raise `jobActiveDeadlineSecs`).
   - `upgrade`: a package hold that could not be set, apt or the network failing, a repository
     that cannot be reached, a package that does not configure. On the node: `/var/log/apt/` and
     `/var/log/dpkg.log`. After a run that was killed in the middle of apt, that pod's log
     ends in "dpkg was interrupted" and the pod fails; the Job's next pod, or a retried Job,
     repairs most states by itself when it starts (`dpkg --configure -a`, then
     `apt-get --fix-broken install`). For a state it cannot repair, the log names the package:
     on the node, `dpkg --configure -a`, then `apt-get install --reinstall <package>`, then
     retry.
2. **Fix the cause**, then choose one:
   - **Retry the node:** `kubectl -n $NS delete job <job>`, then
     `kubectl -n $NS rollout restart deploy/system-upgrade-controller`. The Job is recreated within
     seconds and the node is patched, even outside the window. (On a Plan that was paused or
     abandoned since the failure, the Job is recreated at the next window instead.) If the node is
     still cordoned, its drain cap is counted from when its drain first began: once that is over,
     what is left on the node gets the 10 minute last call and no more. `kubectl uncordon <node>`
     before the retry gives it a whole new cap.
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

**A Job that fails right after it patched its node.** The reboot always costs the Job one pod, so
when earlier attempts have used up the retries (a mirror that was down for half an hour, etcd
unhealthy for hours), the attempt that finally patches and reboots the node is also the one that
fails the Job. The last pod's log ends in "rebooting" and the node is cordoned. "Retry the node"
finishes it: the new Job finds the node patched, waits for it to be Ready and uncordons it.

**A node that comes back from its reboot but does not become Ready** (a kernel or a network
plugin that no longer works) fails its Job: the run after the reboot waits 10 minutes for the node
to be Ready, in each of its attempts, and then stops the round with the node still cordoned. That
is what keeps a bad update from going through every node.

**A node that does not come back from its reboot** at all fails nothing: its Job neither finishes nor
fails, the Plan stops, and the first alert is `OSPatchNodeCordonedTooLong` after 2 days
(`osPatch.prometheusRule.cordonedFor`). Repair the node, or delete the Node object, which removes
the Job.

**A Job whose pod is lost during the drain** (evicted, or its node goes away) starts again from the
gate, with what is left of its drain cap.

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
- **Change another Plan setting** (the drain cap, `HOLD_PACKAGES`, ...): it applies to
  nodes patched from then on; nodes already done keep what they got. Editing these fields, or
  deleting the Plan, while its Job runs makes the controller delete and recreate the Job, killing
  its pod. That is harmless while the pod is still at the gate or draining (the new pod goes on
  with the same cap, counted from when the drain began), and dangerous in the middle of apt. So either check what the Job is doing
  first (`kubectl -n $NS logs job/<job> --all-containers --prefix --tail=20`), or pause the Plan,
  wait until `APPLYING` is empty, edit, and take the pause off. A node that is draining counts as
  in progress, so that can take as long as the cap:
  ```sh
  kubectl -n $NS get plans -o custom-columns=NAME:.metadata.name,APPLYING:.status.applying
  ```
- **Skip a node:** `kubectl label node <node> gluekube.io/os-patch=disabled`. Remove the label to
  include it again: it is then patched at the Plan's next window. **Never label a node that is in
  `APPLYING`**, unless its Job has failed: the Plan would let go of it and start the next node
  while this one is still being patched, and its Job would be deleted part-way. Pause the Plan and
  wait for the node to finish first.
- **A node you had cordoned yourself is uncordoned by its round**: the controller uncordons every
  node it patches. Label it `gluekube.io/os-patch=disabled` to keep the round away from it.
- **Keep a patched node out of service:** a cordon alone does not last. While the node's finished
  Job exists (7 days), the controller uncordons the node again at its next look, within 2 hours
  or at its next restart. Delete the finished Job first (`kubectl -n $NS delete job <job>`), or
  taint the node.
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
  days: ["monday", "wednesday", "friday"]   # the days it opens on (OR), with the same hours each day
  startTime: "09:00"                        # HH:MM; startTime > endTime runs into the next day
  endTime: "15:00"
  timeZone: "UTC"                           # an IANA name, e.g. Europe/Paris
```

The window decides when a node may **start**, and only the controller checks it. A node it has
started finishes, whatever the hour:

- A node that started at the end of the window can wait for etcd, drain for as long as the cap,
  and be patched and rebooted well after the window has closed.
- A node whose Job is retried, or recreated after a failure or a Plan edit, carries on outside the
  window too: the controller counts it as started from its first Job on, even if that Job failed
  before it touched the node. So a failed Job left alone comes back at the next change to the
  Plan, not at the next window (see [When a Job fails](#when-a-job-fails)).
- The run after the reboot waits for nothing (the `done-*` marker): the node is uncordoned at once.

To keep everything inside a quiet period, make the window shorter than that period by the cap + 7h
(two etcd waits of up to 2h, the last call, apt and the reboot), or pause the Plan.

## Long-running workloads

Nothing waits for a workload to finish before a node's drain starts. The drain itself is patient,
up to a hard cap that is set per cluster: `DRAIN_CAP_HOURS` in the Plan's `prepare.envs`, 24 in the
example. It has three stages, all in `prepare.sh`; the Plan itself only cordons the node, so a
node that is already patched is never drained again.

1. **For `DRAIN_CAP_HOURS`: a normal drain**, started again if it fails early. PodDisruptionBudgets
   are honoured, so replicas leave as their replacements become ready. Each evicted pod gets
   `SIGTERM` and its own `terminationGracePeriodSeconds`. A node with nothing slow on it is done in
   minutes.
2. **At the cap: a last call** of 10 minutes (fixed). Budgets no longer count. A pod a budget was still
   protecting gets `SIGTERM` now and its own grace period, at most the last call.
3. **Then nothing more is waited for.** Everything left on the node is shutting down by now.
   etcd is checked once more, apt runs, and the reboot ends whatever is still running.

So a budget, or a long grace period, protects a workload for `DRAIN_CAP_HOURS` and no longer.

- **To change the cap**, change `DRAIN_CAP_HOURS` (whole hours, at least 1) and the two settings
  that follow it:
  `jobActiveDeadlineSecs` (the comment in `examples/os-patch-plans.yaml` gives the sum), and the
  chart value `osPatch.prometheusRule.cordonedFor`, which must stay above the cap + 5h.
- **A Job that should not be restarted elsewhere needs `podReplacementPolicy: Failed`.** Without
  it Kubernetes creates a replacement pod as soon as the old one starts shutting down and counts
  the old one as failed, even when it then finishes cleanly. With it, a pod that exits 0 before the
  cap completes its Job; one cut off at the cap counts as failed.
- **A pod that exits on `SIGTERM` straight away** is not protected by its grace period.
- **A pod still shutting down after the last call is left to the reboot**, which comes minutes
  later: the cap, the last call and apt are all the time it gets. It is never deleted without its
  grace period: that would remove its record while its process still runs, and let a StatefulSet
  start a second copy elsewhere.
- **A slow drain holds up the round**, since nodes go one at a time. With short windows and pods
  that take long to shut down, expect about one such node per window.
- **Control-plane nodes are drained the same way.** The static pods (etcd, the API server) are not
  touched by a drain; they go down with the reboot, which is why the gate insists on a full, healthy
  etcd first.

## Patching and the reboot

- **`apt-get dist-upgrade`**: every pending update from every repository configured on the node.
- **Kubernetes and the container runtime are never upgraded by a round.** `upgrade.sh` holds
  kubeadm, kubelet, kubectl, containerd.io and the Docker packages before apt runs, and stops if a
  hold cannot be set. `HOLD_PACKAGES` in the Plan adds your own; a package dropped from it is
  released at the next round.
- **Every apt and dpkg step is tried up to 10 times, a minute apart.** The host's own apt timers
  can hold apt's locks for minutes, and a mirror can fail once. A step that keeps failing fails the
  Job with the node cordoned and not rebooted.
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

Before the drain, the gate also checks that the Job has enough time left before its
`jobActiveDeadlineSecs` for what is left of the cap, the last call, apt and the reboot. If not, it
stops there, rather than being killed in the middle of apt.

## Rolling out changes

- **A new chart version:** pin each cluster's chart version and move clusters one at a time. It
  starts no round; the scripts it brings are used from the next round on. Do it between rounds
  anyway: a node patched while the chart changes could run one step with the old scripts and the
  next with the new.
- **Controller settings** (`config` in the values): the chart restarts the controller when they
  change. Do it between Jobs.
- **Keep `SYSTEM_UPGRADE_JOB_ACTIVE_DEADLINE_SECONDS_MAX` at `0`:** the Plan's own
  `jobActiveDeadlineSecs` (9d in the example) must be allowed to apply.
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

## The first round on a cluster

Nothing replaces watching one real round. For the first one:

1. Before it: both alerts show under Prometheus' rules; list the PodDisruptionBudgets that allow
   no disruption and the pods with long grace periods, so a slow drain is no surprise.
2. Label every node but one worker `gluekube.io/os-patch=disabled`. Take a control-plane node
   second, then the rest.
3. In the `prepare` log: the etcd check passes with the real certificates, the member count
   equals the control-plane nodes, and the drain ends well inside the cap.
4. In the `upgrade` log: the Kubernetes packages are "set on hold", and the node really reboots.
   The first pod is lost with the reboot; the Job's next pod says "node is back".
5. Afterwards: the node is uncordoned and carries `plan.upgrade.cattle.io/os-patch=<hash>`,
   `kubelet --version` and `containerd --version` are unchanged, and no alert fired.
6. For a control-plane node also: the API stayed reachable through the others, and the next
   node's gate waited until etcd was whole again.
7. Rehearse one failure: delete a Job's pod mid-drain, and retry a failed Job as under
   [When a Job fails](#when-a-job-fails).
8. Note the time per node, and what a node that crosses the end of the window does.

## Control planes and etcd

- The gate wants every control-plane node Ready, every etcd member healthy, and as many voting
  members as control-plane nodes. That keeps a three-member etcd at three before one of them
  reboots.
- **With two members the gate passes and the reboot still costs the quorum**: the API is down
  until that node is back. That is every round on a cluster with two control planes, and the time
  between removing a dead control plane and joining its replacement on a cluster of three. Pause
  the Plan while a control plane is being replaced.
- While a new control plane is joining, the gate waits: a member that is still a learner counts
  as unhealthy.

## Not supported

- etcd outside the cluster's control-plane nodes: the gate looks for the kubeadm etcd pods and
  fails without them.
- Operating systems other than Ubuntu with apt.
