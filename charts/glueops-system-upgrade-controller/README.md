# system-upgrade-controller (GlueOps fork)

Installs the [GlueOps fork](https://github.com/GlueOps/system-upgrade-controller) of
rancher/system-upgrade-controller. With default values it creates exactly what upstream's
`manifests/` create; CI fails if the two differ.

## Install

```sh
helm install system-upgrade oci://ghcr.io/glueops/system-upgrade-controller/system-upgrade-controller \
  --version 0.21.1-glueops.4 --namespace system-upgrade --create-namespace
```

- **Always pass `--version`.** A chart version is the release tag without its `v`
  (`v0.21.1-glueops.4` is chart `0.21.1-glueops.4`). To Helm that is a pre-release of `0.21.1`, so an
  install without `--version`, or with a plain range, finds nothing.
- The chart installs the image of the same release unless `image.*` says otherwise.
- To try a branch, every pushed commit has an untested chart at `--version 0.0.0-sha-<full commit>`,
  which installs that commit's image. Both are deleted after 5 days.
- The namespace must allow privileged pods. Where pod security is enforced:
  `kubectl label namespace system-upgrade pod-security.kubernetes.io/enforce=privileged`
- One release per cluster: the ClusterRoles and their bindings have fixed names.

## Values

| Key | Default | |
|---|---|---|
| `image.registry` / `repository` / `tag` / `digest` | `ghcr.io` / `glueops/system-upgrade-controller` / the chart's release / none | With a `digest` (`sha256:…`) the image is pulled by digest; the tag is kept in the reference only if `tag` is set |
| `image.override` | none | A full image reference; the four keys above are then ignored |
| `kubectl.image.*` | `rancher/kubectl:v1.30.3` | Same five keys. This image runs cordon and drain: keep it within one minor version of the cluster |
| `serviceAccount.name` | the release's namespace | Plans name it in `spec.serviceAccountName`; changing it re-runs every Plan. Empty or not set, it is named after the namespace the release is installed in |
| `resources`, `podAnnotations` | empty | For the controller pod |
| `config` | upstream's | Controller settings by `SYSTEM_UPGRADE_*` name. Read only when the controller starts, so the pod restarts when they change. `null` leaves a key out |
| `namespace.create`, `namespace.labels`, `namespace.annotations` | `false`, the pod security label, none | See below |
| `extraObjects` | none | More objects to deploy. A map is rendered exactly as written; a string is rendered as a template first |
| `osPatch.enabled`, `osPatch.prometheusRule.enabled` | `false`, `false` | GlueKube OS patching, see below |
| `osPatch.prometheusRule.cordonedFor` | `2d` | how long a node may stay cordoned before `OSPatchNodeCordonedTooLong` fires; keep it above the Plan's `DRAIN_CAP_HOURS` + 5h |

Pin by digest in production:

```yaml
image:
  digest: sha256:<the digest the release workflow printed for this version>
```

A pinned digest stays in force when the chart is upgraded: update it with the chart version.

### The Plan CRD

The CRD is in the chart's `crds/` directory, so Helm installs it if it is missing and never changes or
deletes it afterwards, on upgrade or uninstall. Deleting the CRD deletes every Plan. The controller
also creates and updates the CRD itself each time it starts, so it always matches the running image.

That update replaces all of the CRD's labels and annotations, which is why they are not configurable.
The chart's copy carries `argocd.argoproj.io/sync-options: Prune=false,Delete=false`, so Argo CD never
deletes the CRD, and puts the annotation back at each sync.

Where something else installs the CRD (GlueOps' platform-crds bundle), set
`config.SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS: "false"` and leave the chart's copy out (`--skip-crds`,
or `skipCrds: true` in an Argo CD Application). The controller then never writes the CRD: at start it
waits up to a minute for it to be established and exits with an error if it is not, and its
ClusterRole can only read CRDs. Turning the setting back on later is safe: the controller replaces the
CRD with its own copy at the next start.

### The namespace

Helm creates the release namespace itself, so `namespace.create` is off. Under Argo CD, turn it on to
keep the Namespace a tracked object carrying the pod security label and your own annotations.

### Changing settings

A change to `config` or `kubectl.image` restarts the controller. Do it between rounds, when no Plan
has a node in `status.applying`.

## GlueKube OS patching

`osPatch.enabled` adds what GlueOps' OS patching Plan needs on top of the controller: the
`os-patch-scripts` Secret holding the scripts in [files/os-patch](files/os-patch), and the role
those scripts use (`pods/exec` in `kube-system`, for the etcd check).
`osPatch.prometheusRule.enabled` adds alerts for a failed Job and a node cordoned too long. They need
kube-state-metrics, and the PrometheusRule CRD from prometheus-operator: on a cluster without that CRD,
leave the switch off, or the whole install or Argo CD sync fails.

- GlueOps installs the release in namespace `glueops-core-system-upgrade-controller`, and the example
  Plan is written for it. Any other namespace works, and the alerts follow the release's namespace,
  with the example Plan's `namespace` and `serviceAccountName` changed: the ServiceAccount is named after
  the namespace unless `serviceAccount.name` is set.
- [examples/os-patch-values.yaml](examples/os-patch-values.yaml) is the full set of values GlueOps
  deploys with. [examples/os-patch-rendered.yaml](examples/os-patch-rendered.yaml) records what the
  chart renders with it, and CI keeps that in step.
- **A chart upgrade starts no patch round.** The example Plan mounts the Secret with
  `ignoreUpdates: true`, so a round starts when a release is published and not when a script
  changes; the next round runs the new scripts. A Plan that mounts it without `ignoreUpdates`
  hashes it, and then every change to a script patches every node. Pin the chart version per
  cluster and move clusters one at a time.
- Turn `osPatch.enabled` off, or uninstall the release, only between rounds. Argo CD keeps the Secret
  (it is annotated `Prune=false,Delete=false`), but Helm deletes it along with the role and the
  ServiceAccount, and a Job whose pod restarts after that fails or hangs with its node cordoned.
- The Plan itself is not part of the chart: copy
  [examples/os-patch-plans.yaml](examples/os-patch-plans.yaml) per cluster. It follows a release
  channel, so publishing a release starts a patch round.
- [OS-PATCHING.md](OS-PATCHING.md) is the runbook: what a round does to a node, starting a round,
  pausing, abandoning a round, and what to do when a Job fails. The alerts link to it.

## Argo CD

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: acmecorp-system-upgrade-controller
  namespace: argocd
spec:
  project: default
  destination:
    name: acmecorp
    namespace: glueops-core-system-upgrade-controller
  source:
    repoURL: ghcr.io/glueops/system-upgrade-controller
    chart: system-upgrade-controller
    targetRevision: 0.21.1-glueops.4          # exact version; ranges do not match pre-release versions
    helm:
      releaseName: system-upgrade
      valuesObject:
        # the contents of examples/os-patch-values.yaml, with kubectl.image.tag set for this cluster
  syncPolicy:
    automated: {prune: true, selfHeal: true}
```

`selfHeal` matters: after each controller restart the CRD's annotation is gone until Argo CD puts it
back.

### Moving an existing Application to the chart

An Application that deploys upstream's manifests owns the Namespace and, usually, the CRD; GlueOps'
kustomize deployment also owns the scripts Secret and its roles. Whatever drops out of what the
Application renders is deleted once pruning is on: without the Namespace or the CRD every Plan and
running Job goes. So:

1. Do it between rounds, when no Plan has a node in `status.applying`. For GlueOps' deployment,
   delete its two Plans first, when both are `Complete`: they run scripts this chart no longer
   has (see [OS-PATCHING.md](OS-PATCHING.md#install)).
2. Keep the Application's name and destination namespace. Set `serviceAccount.name` to the one deployed
   today, and `namespace.create: true` with the `Prune=false,Delete=false` annotation. For GlueOps'
   deployment use `examples/os-patch-values.yaml`, which also sets `osPatch.enabled`. The chart's object
   names are the deployed ones, so what the chart still has is adopted in place; the role for the
   old lock Lease drops out and is pruned.
3. Turn automated pruning off, change the Application's `source` to the chart, and look at
   `argocd app diff`.
4. Sync, and check that the Namespace and the CRD are in sync and that nothing you want to keep is
   marked as requiring pruning. Only then turn pruning back on.
