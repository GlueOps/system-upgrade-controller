# System Upgrade Controller

## GlueOps fork

This is [rancher/system-upgrade-controller](https://github.com/rancher/system-upgrade-controller) with
changes to when a Plan starts nodes and when it takes a new version. The Plan CRD and the manifests are
upstream's, so existing Plans work unchanged, with one exception: a window over midnight on only some
days of the week opens at other hours than upstream, so check its `days` (see the table).

### What is different

| | Upstream v0.21.1 | This fork |
|---|---|---|
| **Window** (`spec.window`) | Checked only before the first node. Once a rollout has begun, nodes keep starting after the window closes. | Checked before every node. A node that is being upgraded finishes; the rest wait for the next window and the Plan reports `Waiting`. |
| **Window over midnight** (`startTime` later than `endTime`) | `days` is checked against the current day: `monday`, 21:00 to 03:00, is open on Monday from 00:00 to 03:00 and from 21:00 to midnight. | `days` are the days the window opens on: the same window is open from Monday 21:00 to Tuesday 03:00. |
| **New version or Secret while a node is being upgraded** | Adopted at once. A second upgrade of that node is queued behind the running one. | Waits at least until that node is done. |
| **Newer version from a `spec.channel`, mid-round** | Adopted the next time the channel is asked. | Waits until the Plan is `Complete`, however many windows that takes. A failed Job does not release it. Of several released meanwhile, only the newest gets a round. |
| **Stopping by hand** | No equivalent. | `pause` and `abandon-round` annotations on the Plan. |
| **Channel that never answers** | No timeout: the Plan stops. | 30 second timeout, then a retry. |
| **How often the channel is asked** | On every sync once the polling interval has passed. | Once per polling interval (15 minutes). |
| **Plan CRD** | Created, or replaced in full, at every start. Replacing it drops every label and annotation another installer set. | The same by default. With `SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS=false` the controller never writes the CRD: it waits up to a minute at start for one installed by something else, and does not start without it. |
| **Channel answer that is not a version** | Rolled out as a version: `releases` for a repository without releases, `latest` for a renamed one. | Refused with a `ResolveFailed` event. The Plan keeps the version it has. |

The round rule applies to Plans with a `spec.channel`. A `spec.version` or Secret changed by hand is
only held while a node is being upgraded.

GlueOps' OS patching runs on these rules: its runbook is
[OS-PATCHING.md](charts/glueops-system-upgrade-controller/OS-PATCHING.md).

### Pause a Plan or abandon a round

With both, a node that is being upgraded finishes first.

```sh
# stop starting nodes, and start again
kubectl -n <namespace> annotate plan <plan> glueops.upgrade.cattle.io/pause=true
kubectl -n <namespace> annotate plan <plan> glueops.upgrade.cattle.io/pause-
# drop the rest of this round and move on to the channel's newest version
kubectl -n <namespace> annotate plan <plan> --overwrite glueops.upgrade.cattle.io/abandon-round="$(
  kubectl -n <namespace> get plan <plan> -o jsonpath='{.status.latestVersion}')"
```

- `pause` works with any value but `false`.
- `abandon-round` names the version it abandons, so it applies to that round only and can stay on the
  Plan. A value that is not the Plan's `status.latestVersion` does nothing.
- If the Plan is managed from Git, put the annotation there.
- `kubectl -n <namespace> get plan <plan> -o jsonpath='{.status.conditions}'` shows `Paused` or
  `Abandoned` once no node is in progress.

### When a Job fails

On a Plan with a `spec.channel`, a newer version waits for a person.

| To | Do |
|---|---|
| Retry the node on the same version | Delete the failed Job and restart the controller. |
| Move on to the channel's newest version | Set `abandon-round` and delete the failed Job. |

A failed Job that is left alone is removed after its time to live, and things then move on by
themselves: the node is retried at the next change to the Plan, or, on a paused Plan with no other node
done, the newer version is adopted. While a Plan is paused or abandoned, a node whose Job failed is left
alone, also when the Job is deleted.

### Good to know

- **Timing.** The channel is asked every 15 minutes while it can be reached, so a release, or
  abandoning a round, takes effect up to 15 minutes later.
- **A window over midnight.** List only the days it opens on. With `monday` and `tuesday`, 21:00 to
  03:00, it is open on Monday night and on Tuesday night. `timeZone` is an IANA name, such as
  `America/Los_Angeles`.
- **A fix before the window.** A release replaces an earlier one that no node has started on, so a fix
  published at least 15 minutes before the window opens is what the nodes get.
- **Do not delete a release to stop a round.** Clusters that adopted it carry on, and the release
  before it then gets a round. Stop with `pause`; move on with a newer release.
- **What is waiting.** A held version shows as a `Held` event and in the Plan's `LatestResolved`
  condition. For a channel it shows only between nodes: while a node is being upgraded the channel is
  not asked.
- **`ResolveFailed`: "Ignoring what Spec.Channel resolved to".** The channel did not answer with a
  version, for example because the repository has no release yet or was renamed. Fix the channel URL or
  publish a release.

### Limits

- The hold and the round rule are always on; there is no setting for either.
- A `spec.version` or Secret changed by hand is adopted between nodes, and nodes already done are then
  upgraded again. With `concurrency` above 1 there is rarely such a gap, so the change usually waits
  until the round is done.
- A Job that neither finishes nor fails holds the Plan's version until its deadline, or for ever
  without one. Deleting the Job lets a `spec.version` or Secret change through within a minute, but it
  kills the Job's pod, whatever it is doing on the node.
- The hold does not protect a running Job from other changes: editing other Plan fields, disabling or
  relabelling its node, deleting the Plan, or restarting the controller with changed settings.
- An abandoned round with no newer version in the channel stays stopped until one appears or the
  annotation is removed.
- Nothing alerts on a Plan that stays paused, abandoned or not `Complete`: the controller has no
  metrics.

### Image and chart

| | |
|---|---|
| Image | `ghcr.io/glueops/system-upgrade-controller:<upstream tag>-glueops.<N>`. Public: no pull secret needed. |
| Helm chart | `oci://ghcr.io/glueops/system-upgrade-controller/system-upgrade-controller`, version `<upstream tag without its v>-glueops.<N>`. Installs the image of the same release. See [the chart's README](charts/glueops-system-upgrade-controller/README.md). |
| Test builds | Every commit pushed to a branch gets an untested image `sha-<commit>` and chart `0.0.0-sha-<commit>`. Both are deleted after 5 days. |
| Release notes | On the [GitHub Release](https://github.com/GlueOps/system-upgrade-controller/releases) of each version from `v0.21.1-glueops.6` on. From `v0.21.1-glueops.8` on, anything to check before upgrading is at the top. |
| Not published | A `latest` tag. |

Releases are the [`-glueops.<N>` tags](https://github.com/GlueOps/system-upgrade-controller/tags). Any
chart under `charts/system-upgrade-controller` is Rancher's and is not what this fork ships. Building,
testing and releasing are in [AGENTS.md](AGENTS.md).

## Introduction

This project aims to provide a general-purpose, Kubernetes-native upgrade controller (for nodes).
It introduces a new CRD, the **Plan**, for defining any and all of your upgrade policies/requirements.
A **Plan** is an outstanding intent to mutate nodes in your cluster.
For up-to-date details on defining a plan please review [v1/types.go](pkg/apis/upgrade.cattle.io/v1/types.go).

![diagram](doc/architecture.png "The Controller manages Plans by selecting Nodes to run upgrade Jobs on.
 A Plan defines which Nodes are eligible for upgrade by specifying a label selector.
 When a Job has run to completion successfully the Controller will label the Node
 on which it ran according to the Plan that was applied by the Job.")

### Presentations and Recordings

#### April 14, 2020
[CNCF Member Webinar: Declarative Host Upgrades From Within Kubernetes](https://www.cncf.io/webinars/declarative-host-upgrades-from-within-kubernetes/)
- [Slides](https://www.cncf.io/wp-content/uploads/2020/08/CNCF-Webinar-System-Upgrade-Controller-1.pdf)
- [Video](https://www.youtube.com/watch?v=uHF6C0GKjlA)

#### March 4, 2020
[Rancher Online Meetup: Automating K3s Cluster Upgrades](https://info.rancher.com/online-meetup-automating-k3s-cluster-upgrades)
- [Video](https://www.youtube.com/watch?v=UsPV8cZX8BY)

### Considerations

Purporting to support general-purpose node upgrades (essentially, arbitrary mutations) this controller attempts
minimal imposition of opinion. Our design constraints, such as they are:

- content delivery via container image a.k.a. container command pattern
- operator-overridable command(s)
- a very privileged job/pod/container:
  - host IPC, NET, and PID
  - CAP_SYS_BOOT
  - host root file-system mounted at `/host` (read/write)
- optional opt-in/opt-out via node labels
- optional cordon/drain a la `kubectl`

_Additionally, one should take care when defining upgrades by ensuring that such are idempotent--**there be dragons**._

## Deploying

The most up-to-date manifest is usually [manifests/system-upgrade-controller.yaml](manifests/system-upgrade-controller.yaml)
but since release v0.4.0 a manifest specific to the release has been created and uploaded to the release artifacts page.
See [releases/download/v0.4.0/system-upgrade-controller.yaml](https://github.com/rancher/system-upgrade-controller/releases/download/v0.4.0/system-upgrade-controller.yaml)

But in the time-honored tradition of `curl ${script} | sudo sh -` here is a nice one-liner:

```shell script
# Y.O.L.O.
kubectl apply -k github.com/rancher/system-upgrade-controller
```

## API Documentation

Autogenerated API docs for `upgrade.cattle.io/v1 Plan` are available at [doc/plan.md](doc/plan.md#Plan)

### Example Plans

- [examples/k3s-upgrade.yaml](examples/k3s-upgrade.yaml)
  - Demonstrates upgrading k3s itself.
- [examples/ubuntu/bionic.yaml](examples/ubuntu/bionic.yaml)
  - Demonstrates upgrading, apt-get style, arbitrary packages at pinned versions.
- [examples/ubuntu/bionic/linux-kernel-aws.yaml](examples/ubuntu/bionic/linux-kernel-aws.yaml)
  - Demonstrates upgrading the kernel on Ubuntu 18.04 EC2 instances on AWS.
- [examples/ubuntu/bionic/linux-kernel-virtual-hwe-18.04.yaml](examples/ubuntu/bionic/linux-kernel-virtual-hwe-18.04.yaml)
  - Demonstrates upgrading the kernel on Ubuntu 18.04 (to the HWE version) on generic virtual machines.


Below is an example Plan developed for [k3OS](https://github.com/rancher/k3os) that implements something like an
`rsync` of content from the container image to the host, preceded by a remount if necessary, immediately followed by a reboot.

```
---
apiVersion: upgrade.cattle.io/v1
kind: Plan

metadata:
  # This `name` should be short but descriptive.
  name: k3os-latest

  # The same `namespace` as is used for the system-upgrade-controller Deployment.
  namespace: k3os-system

spec:
  # The maximum number of concurrent nodes to apply this update on.
  concurrency: 1

  # The value for `channel` is assumed to be a URL that returns HTTP 302 with the last path element of the value
  # returned in the Location header assumed to be an image tag (after munging "+" to "-").
  channel: https://github.com/rancher/k3os/releases/latest

  # Providing a value for `version` will prevent polling/resolution of the `channel` if specified.
  version: v0.10.0

  # Select which nodes this plan can be applied to.
  nodeSelector:
    matchExpressions:
      # This limits application of this upgrade only to nodes that have opted in by applying this label.
      # Additionally, a value of `disabled` for this label on a node will cause the controller to skip over the node.
      # NOTICE THAT THE NAME PORTION OF THIS LABEL MATCHES THE PLAN NAME. This is related to the fact that the
      # system-upgrade-controller will tag the node with this very label having the value of the applied plan.status.latestHash.
      - {key: plan.upgrade.cattle.io/k3os-latest, operator: Exists}
      # This label is set by k3OS, therefore a node without it should not apply this upgrade.
      - {key: k3os.io/mode, operator: Exists}
      # Additionally, do not attempt to upgrade nodes booted from "live" CDROM.
      - {key: k3os.io/mode, operator: NotIn, values: ["live"]}

  # The service account for the pod to use. As with normal pods, if not specified the `default` service account from the namespace will be assigned.
  # See https://kubernetes.io/docs/tasks/configure-pod-container/configure-service-account/
  serviceAccountName: k3os-upgrade

  # Specify which node taints should be tolerated by pods applying the upgrade.
  # Anything specified here is appended to the default of:
  # - {key: node.kubernetes.io/unschedulable, effect: NoSchedule, operator: Exists}
  tolerations:
  - {key: kubernetes.io/arch, effect: NoSchedule, operator: Equal, value: amd64}
  - {key: kubernetes.io/arch, effect: NoSchedule, operator: Equal, value: arm64}
  - {key: kubernetes.io/arch, effect: NoSchedule, operator: Equal, value: s390x}

  # The prepare init container, if specified, is run before cordon/drain which is run before the upgrade container.
  # Shares the same format as the `upgrade` container.
  prepare:
    # If not present, the tag portion of the image will be the value from `.status.latestVersion` a.k.a. the resolved version for this plan.
    image: alpine:3.18
    command: [sh, -c]
    args: ["echo '### ENV ###'; env | sort; echo '### RUN ###'; find /run/system-upgrade | sort"]

  # If left unspecified, no drain will be performed.
  # See:
  # - https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/
  # - https://kubernetes.io/docs/reference/generated/kubectl/kubectl-commands#drain
  drain:
    # deleteLocalData: true  # default
    # ignoreDaemonSets: true # default
    force: true
    # Use `disableEviction == true` and/or `skipWaitForDeleteTimeout > 0` to prevent upgrades from hanging on small clusters.
    # disableEviction: false # default, only available with kubectl >= 1.18
    # skipWaitForDeleteTimeout: 0 # default, only available with kubectl >= 1.18

  # If `drain` is specified, the value for `cordon` is ignored.
  # If neither `drain` nor `cordon` are specified and the node is marked as `schedulable=false` it will not be marked as `schedulable=true` when the apply job completes.
  cordon: true

  upgrade:
    # If not present, the tag portion of the image will be the value from `.status.latestVersion` a.k.a. the resolved version for this plan.
    image: rancher/k3os
    command: [k3os, --debug]
    # It is safe to specify `--kernel` on overlay installations as the destination path will not exist and so the
    # upgrade of the kernel component will be skipped (with a warning in the log).
    args:
      - upgrade
      - --kernel
      - --rootfs
      - --remount
      - --sync
      - --reboot
      - --lock-file=/host/run/k3os/upgrade.lock
      - --source=/k3os/system
      - --destination=/host/k3os/system
```

## Building

Go binaries are built with `registry.suse.com/rancher/appco-go` in a multi-stage Dockerfile.
The controller runtime image uses `scratch` to preserve support for all existing release platforms, including 32-bit ARM.

```shell script
make
```

## Running

Use `./bin/system-upgrade-controller`.

Also see [`manifests/system-upgrade-controller.yaml`](manifests/system-upgrade-controller.yaml) that spells out what a
"typical" deployment might look like with default environment variables that parameterize various operational aspects
of the controller and the resources spawned by it.

## Testing

Integration tests are bundled as a [Sonobuoy plugin](https://sonobuoy.io/docs/v0.19.0/plugins/) that expects to be run within a pod.
To verify locally:

```shell script
make e2e
```

This will, via Dapper, stand up a local cluster (using docker-compose) and then run the Sonobuoy plugin against/within it.
The Sonobuoy results are parsed and a `Status: passed` results in a clean exit, whereas `Status: failed` exits non-zero.

Alternatively, if you have a working cluster and Sonobuoy installation, provided you've pushed the images (consider building with
something like `make REPO=dweomer TAG=dev`), then you can run the e2e tests thusly:

```shell script
sonobuoy run --plugin dist/artifacts/system-upgrade-controller-e2e-tests.yaml --wait
sonobuoy results $(sonobuoy retrieve)
```

## Usage in Rancher

System Upgrade Controller (SUC) is packaged as a Helm chart and distributed with Rancher. 
The chart is maintained in the `rancher/charts` repository, with branches corresponding to Rancher release lines.

The table below shows the SUC chart and controller versions used by each supported Rancher release line.

| Rancher Release Line | SUC Chart Version | SUC Version |
| -------------------- | ----------------- | ----------- |
| `v2.15`              | `110.0.0`         | `v0.20.1`   |
| `v2.14`              | `109.0.2`         | `v0.19.1`   |
| `v2.13`              | `108.0.0`         | `v0.17.0`   |
| `v2.12`              | `107.0.1`         | `v0.16.3`   |

> **Note:** The chart and SUC versions shown above are examples and may change over time as Rancher patch releases update their dependencies.


## License
Copyright (c) 2019-2026 [Rancher Labs, Inc.](http://rancher.com)

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

[http://www.apache.org/licenses/LICENSE-2.0](http://www.apache.org/licenses/LICENSE-2.0)

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
