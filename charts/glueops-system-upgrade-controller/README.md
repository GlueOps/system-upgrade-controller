# system-upgrade-controller (GlueOps fork)

Installs the [GlueOps fork](https://github.com/GlueOps/system-upgrade-controller) of
rancher/system-upgrade-controller. With default values it creates exactly what upstream's
`manifests/` create; CI fails if the two differ.

## Install

```sh
helm install system-upgrade oci://ghcr.io/glueops/system-upgrade-controller/system-upgrade-controller \
  --version 0.21.1-glueops.2 --namespace system-upgrade --create-namespace
```

- **Always pass `--version`.** A chart version is the release tag without its `v`
  (`v0.21.1-glueops.2` is chart `0.21.1-glueops.2`). To Helm that is a pre-release of `0.21.1`, so an
  install without `--version`, or with a plain range, finds nothing.
- The chart installs the image of the same release unless `image.*` says otherwise.
- To try a branch, every pushed commit has an untested chart at `--version 0.0.0-sha-<full commit>`,
  which installs that commit's image.
- The namespace must allow privileged pods. Where pod security is enforced:
  `kubectl label namespace system-upgrade pod-security.kubernetes.io/enforce=privileged`
- One release per cluster: the ClusterRoles and their bindings have fixed names.

## Values

| Key | Default | |
|---|---|---|
| `image.registry` / `repository` / `tag` / `digest` | `ghcr.io` / `glueops/system-upgrade-controller` / the chart's release / none | With a `digest` (`sha256:…`) the image is pulled by digest; the tag is kept in the reference only if `tag` is set |
| `image.override` | none | A full image reference; the four keys above are then ignored |
| `kubectl.image.*` | `rancher/kubectl:v1.30.3` | Same five keys. This image runs cordon and drain: keep it within one minor version of the cluster |
| `serviceAccount.name` | `system-upgrade` | Plans name it in `spec.serviceAccountName`; changing it re-runs every Plan |
| `resources`, `podAnnotations` | empty | For the controller pod |
| `config` | upstream's | Controller settings by `SYSTEM_UPGRADE_*` name. Read only when the controller starts, so the pod restarts when they change. `null` leaves a key out |
| `namespace.create`, `namespace.labels`, `namespace.annotations` | `false`, the pod security label, none | See below |
| `extraObjects` | none | More objects to deploy. A map is rendered exactly as written; a string is rendered as a template first |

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

### The namespace

Helm creates the release namespace itself, so `namespace.create` is off. Under Argo CD, turn it on to
keep the Namespace a tracked object carrying the pod security label and your own annotations.

### Changing settings

A change to `config` or `kubectl.image` restarts the controller. Do it between rounds, when no Plan
has a node in `status.applying`.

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
    namespace: system-upgrade
  source:
    repoURL: ghcr.io/glueops/system-upgrade-controller
    chart: system-upgrade-controller
    targetRevision: 0.21.1-glueops.2          # exact version; ranges do not match pre-release versions
    helm:
      releaseName: system-upgrade
      valuesObject:
        kubectl:
          image: {tag: v1.35.6}
        resources:
          requests: {cpu: 10m, memory: 64Mi}
          limits: {memory: 256Mi}
        config:
          SYSTEM_UPGRADE_JOB_IMAGE_PULL_POLICY: IfNotPresent
          SYSTEM_UPGRADE_JOB_BACKOFF_LIMIT: "3"
          SYSTEM_UPGRADE_JOB_TTL_SECONDS_AFTER_FINISH: "604800"
          SYSTEM_UPGRADE_JOB_ACTIVE_DEADLINE_SECONDS_MAX: "0"
        namespace:
          create: true
          annotations: {argocd.argoproj.io/sync-options: "Prune=false,Delete=false"}
        extraObjects:
          # rendered as written, so Prometheus' own {{ $labels.x }} needs no escaping
          - apiVersion: monitoring.coreos.com/v1
            kind: PrometheusRule
            metadata: {name: os-patch, namespace: system-upgrade}
            spec:
              groups:
                - name: os-patch
                  rules:
                    - alert: OSPatchJobFailed
                      expr: kube_job_failed{namespace="system-upgrade", condition="true"} > 0
                      annotations:
                        summary: 'Job {{ $labels.job_name }} failed'
  syncPolicy:
    automated: {prune: true, selfHeal: true}
```

`selfHeal` matters: after each controller restart the CRD's annotation is gone until Argo CD puts it
back.

### Moving an existing Application to the chart

An Application that deploys upstream's manifests owns the Namespace and, usually, the CRD. If either
drops out of what the Application renders and pruning is on, Argo CD deletes it, and with it every
Plan, Secret and running Job. So:

1. Do it between rounds, when no Plan has a node in `status.applying`.
2. Keep the Application's name and destination namespace. Set `serviceAccount.name` to the one deployed
   today, and `namespace.create: true` with the `Prune=false,Delete=false` annotation, as in the example
   above. The chart's object names are upstream's, so everything else is adopted in place.
3. Turn automated pruning off, change the Application's `source` to the chart, and look at
   `argocd app diff`.
4. Sync, and check that the Namespace and the CRD are in sync and that nothing you want to keep is
   marked as requiring pruning. Only then turn pruning back on.
