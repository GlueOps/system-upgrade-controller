package upgrade

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/rancher/system-upgrade-controller/pkg/apis/condition"
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradectlv1 "github.com/rancher/system-upgrade-controller/pkg/generated/controllers/upgrade.cattle.io/v1"
	upgradejob "github.com/rancher/system-upgrade-controller/pkg/upgrade/job"
	upgradenode "github.com/rancher/system-upgrade-controller/pkg/upgrade/node"
	upgradeplan "github.com/rancher/system-upgrade-controller/pkg/upgrade/plan"
	"github.com/rancher/wrangler/v3/pkg/generic"
	"github.com/sirupsen/logrus"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/runtime"
)

var (
	validated = condition.Cond(upgradeapiv1.PlanSpecValidated)
	resolved  = condition.Cond(upgradeapiv1.PlanLatestResolved)
	complete  = condition.Cond(upgradeapiv1.PlanComplete)
)

func (ctl *Controller) handlePlans(ctx context.Context) error {
	jobs := ctl.batchFactory.Batch().V1().Job()
	nodes := ctl.coreFactory.Core().V1().Node()
	plans := ctl.upgradeFactory.Upgrade().V1().Plan()
	secrets := ctl.coreFactory.Core().V1().Secret()
	secretsCache := secrets.Cache()
	recorder := ctl.recorder

	// process plan events, mutating status accordingly
	upgradectlv1.RegisterPlanStatusHandler(ctx, plans, "", ctl.Name,
		func(obj *upgradeapiv1.Plan, status upgradeapiv1.PlanStatus) (upgradeapiv1.PlanStatus, error) {
			if obj == nil {
				return status, nil
			}
			logrus.Debugf("PLAN STATUS HANDLER: plan=%s/%s@%s, status=%+v", obj.Namespace, obj.Name, obj.ResourceVersion, status)

			// ensure that the complete status is present
			complete.CreateUnknownIfNotExists(obj)

			// validate plan, and generate events for transitions
			validated.CreateUnknownIfNotExists(obj)
			if err := upgradeplan.Validate(obj, secretsCache); err != nil {
				if !validated.IsFalse(obj) {
					recorder.Eventf(obj, corev1.EventTypeWarning, "ValidateFailed", "Failed to validate plan: %v", err)
				}
				validated.SetError(obj, "Error", err)
				return upgradeplan.DigestStatus(obj, secretsCache)
			}
			if !validated.IsTrue(obj) {
				recorder.Event(obj, corev1.EventTypeNormal, "Validated", "Plan is valid")
			}
			validated.SetError(obj, "PlanIsValid", nil)

			// A new version would make the Job handler delete a Job that is in the middle of upgrading
			// a node, and a changed Secret would queue a second Job behind it. So while a node is in
			// progress nothing is resolved or digested: the Plan keeps the version and hash it has.
			if held, err := ctl.holdLatest(obj, jobs.Cache(), nodes.Cache(), secretsCache); held || err != nil {
				// deleting a Job does not sync its Plan, so look again: that is how a hold is let go by hand
				plans.EnqueueAfter(obj.Namespace, obj.Name, time.Minute)
				return obj.Status, err
			}

			// resolve version from spec or channel, and generate events for transitions
			resolved.CreateUnknownIfNotExists(obj)
			// raise error if neither version nor channel are set. this is handled separate from other validation.
			if obj.Spec.Version == "" && obj.Spec.Channel == "" {
				if !resolved.IsFalse(obj) {
					recorder.Event(obj, corev1.EventTypeWarning, "ResolveFailed", upgradeapiv1.ErrPlanUnresolvable.Error())
				}
				resolved.SetError(obj, "Error", upgradeapiv1.ErrPlanUnresolvable)
				return upgradeplan.DigestStatus(obj, secretsCache)
			}
			// use static version from spec if set
			if obj.Spec.Version != "" {
				latest := upgradeplan.MungeVersion(obj.Spec.Version)
				if !resolved.IsTrue(obj) || obj.Status.LatestVersion != latest {
					// Version has changed, set complete to false and emit event
					recorder.Eventf(obj, corev1.EventTypeNormal, "Resolved", "Resolved latest version from Spec.Version: %s", latest)
					complete.False(obj)
					complete.Message(obj, "")
					complete.Reason(obj, "Resolved")
				}
				obj.Status.LatestVersion = latest
				resolved.SetError(obj, "Version", nil)
				return upgradeplan.DigestStatus(obj, secretsCache)
			}
			// re-enqueue a sync at the next channel polling interval, if the LastUpdated time
			// on the resolved status indicates that the interval has not been reached.
			if resolved.IsTrue(obj) {
				if lastUpdated, err := time.Parse(time.RFC3339, resolved.GetLastUpdated(obj)); err == nil {
					if interval := time.Since(lastUpdated); interval < upgradeplan.PollingInterval {
						plans.EnqueueAfter(obj.Namespace, obj.Name, upgradeplan.PollingInterval-interval)
						return status, nil
					}
				}
			}
			// no static version, poll the channel to get latest version
			// Upstream asks again on every sync once the interval has passed; this makes it once an interval.
			if wait := ctl.channelWait(obj); wait > 0 {
				plans.EnqueueAfter(obj.Namespace, obj.Name, wait)
				return status, nil
			}
			// upstream sets no timeout, and a channel that never answers would stop the Plan for good
			channelCtx, cancel := context.WithTimeout(ctx, channelTimeout)
			latest, err := upgradeplan.ResolveChannel(channelCtx, obj.Spec.Channel, obj.Status.LatestVersion, ctl.clusterID)
			cancel()
			if err != nil {
				if !resolved.IsFalse(obj) {
					recorder.Eventf(obj, corev1.EventTypeWarning, "ResolveFailed", "Failed to resolve latest version from Spec.Channel: %v", err)
				}
				return status, err
			}
			latest = upgradeplan.MungeVersion(latest)
			// A round stays on one version: a new one from the channel waits for the round to complete.
			if held, err := ctl.holdRound(obj, latest, nodes.Cache()); held || err != nil {
				if err != nil {
					return status, err
				}
				return upgradeplan.DigestStatus(obj, secretsCache)
			}
			if !resolved.IsTrue(obj) || obj.Status.LatestVersion != latest {
				// Version has changed, set complete to false and emit event
				recorder.Eventf(obj, corev1.EventTypeNormal, "Resolved", "Resolved latest version from Spec.Channel: %s", latest)
				complete.False(obj)
				complete.Message(obj, "")
				complete.Reason(obj, "Resolved")
			}
			obj.Status.LatestVersion = latest
			resolved.SetError(obj, "Channel", nil)
			return upgradeplan.DigestStatus(obj, secretsCache)
		},
	)

	// process plan events by creating jobs to apply the plan
	upgradectlv1.RegisterPlanGeneratingHandler(ctx, plans, ctl.apply.WithCacheTypes(nodes, secrets).WithGVK(jobs.GroupVersionKind()).WithDynamicLookup().WithNoDelete(), "", ctl.Name,
		func(obj *upgradeapiv1.Plan, status upgradeapiv1.PlanStatus) (objects []runtime.Object, _ upgradeapiv1.PlanStatus, _ error) {
			if obj == nil {
				return objects, status, nil
			}

			logrus.Debugf("PLAN GENERATING HANDLER: plan=%s/%s@%s, status=%+v", obj.Namespace, obj.Name, obj.ResourceVersion, status)
			// return early without selecting nodes if the plan is not validated and resolved
			if !validated.IsTrue(obj) || !resolved.IsTrue(obj) {
				complete.SetError(obj, "NotReady", ErrPlanNotReady)
				return objects, status, nil
			}

			// select nodes to apply the plan on based on nodeSelector, plan hash, and concurrency
			concurrentNodes, err := upgradeplan.SelectConcurrentNodes(obj, nodes.Cache())
			if err != nil {
				recorder.Eventf(obj, corev1.EventTypeWarning, "SelectNodesFailed", "Failed to select Nodes: %v", err)
				complete.SetError(obj, "SelectNodesFailed", err)
				return objects, status, err
			}

			// Spec.Window is a per-node start gate: outside the window only nodes that are already
			// in Status.Applying keep their Jobs, so they can finish (or retry), and no new node is started.
			selectedCount := len(concurrentNodes)
			// A person can stop a Plan from starting nodes, in the same way: see upgradeplan.Stopped.
			stopped, applying, err := ctl.stopped(obj, jobs.Cache(), nodes.Cache())
			if err != nil {
				return objects, status, err
			}
			concurrentNodes, decision := upgradeplan.FilterNodesForWindow(obj.Spec.Window, stopped != "", applying, concurrentNodes, time.Now())
			if decision == upgradeplan.WindowWait && stopped != "" {
				ctl.stopPlan(obj, stopped)
				return nil, obj.Status, nil
			}
			if decision == upgradeplan.WindowWait {
				// Nodes are waiting to start; enqueue the plan to check again in a minute
				// to see if we're within the window yet.
				if complete.GetReason(obj) != "Waiting" {
					recorder.Eventf(obj, corev1.EventTypeNormal, "Waiting", "Waiting for start of Spec.Window to sync Jobs for version %s. Hash: %s", obj.Status.LatestVersion, obj.Status.LatestHash)
				}
				plans.EnqueueAfter(obj.Namespace, obj.Name, time.Minute)
				// No node is in progress any more. Forget the ones that finished, so that a new
				// version resolved while waiting cannot restart them outside the window.
				obj.Status.Applying = nil
				complete.SetError(obj, "Waiting", ErrOutsideWindow)
				return nil, obj.Status, nil
			}
			if len(concurrentNodes) < selectedCount {
				// Some nodes are held back while others finish; check again in a minute as well.
				plans.EnqueueAfter(obj.Namespace, obj.Name, time.Minute)
			}

			// Create an upgrade job for each node, and add the node name to Status.Applying
			// Note that this initially creates paused jobs, and then on a second pass once
			// the node has been added to Status.Applying the job parallelism is patched to 1
			// to unpause the job. Ref: https://github.com/rancher/system-upgrade-controller/issues/134
			concurrentNodeNames := make([]string, len(concurrentNodes))
			for i := range concurrentNodes {
				node := concurrentNodes[i]
				// Validate Windows nodes have kubectl image configured before creating job
				if node.Labels["kubernetes.io/os"] == "windows" && upgradejob.KubectlImageWindows == "" {
					err := fmt.Errorf("SYSTEM_UPGRADE_JOB_KUBECTL_IMAGE_WINDOWS is required when targeting Windows nodes")
					recorder.Eventf(obj, corev1.EventTypeWarning, "ValidationFailed", "Failed to create job for node %s: %v", node.Name, err)
					complete.SetError(obj, "ValidationFailed", err)
					return objects, status, err
				}
				objects = append(objects, upgradejob.New(obj, node, ctl.Name))
				concurrentNodeNames[i] = upgradenode.Hostname(node)
			}

			if len(concurrentNodeNames) > 0 {
				// If the node list has changed, update Applying status with new node list and emit an event
				if !slices.Equal(obj.Status.Applying, concurrentNodeNames) {
					recorder.Eventf(obj, corev1.EventTypeNormal, "SyncJob", "Jobs synced for version %s on Nodes %s. Hash: %s",
						obj.Status.LatestVersion, strings.Join(concurrentNodeNames, ","), obj.Status.LatestHash)
					obj.Status.Applying = concurrentNodeNames[:]
					complete.False(obj)
					complete.Message(obj, "")
					complete.Reason(obj, "SyncJob")
				}
			} else {
				// set PlanComplete to true when no nodes have been selected,
				// and emit an event if the plan just completed
				if !complete.IsTrue(obj) {
					recorder.Eventf(obj, corev1.EventTypeNormal, "Complete", "Jobs complete for version %s. Hash: %s",
						obj.Status.LatestVersion, obj.Status.LatestHash)
				}
				obj.Status.Applying = nil
				complete.SetError(obj, "Complete", nil)
			}

			return objects, obj.Status, nil
		},
		&generic.GeneratingHandlerOptions{
			AllowClusterScoped:            true,
			NoOwnerReference:              true,
			UniqueApplyForResourceVersion: true,
		},
	)

	return nil
}
