package upgrade

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"

	upgradeapi "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io"
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradeplan "github.com/rancher/system-upgrade-controller/pkg/upgrade/plan"
	batchctlv1 "github.com/rancher/wrangler/v3/pkg/generated/controllers/batch/v1"
	corectlv1 "github.com/rancher/wrangler/v3/pkg/generated/controllers/core/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/labels"
)

var (
	errStopped = errors.New("the Plan is marked with " + upgradeplan.AnnotationPause + " or " + upgradeplan.AnnotationAbandonRound)

	channelAsked sync.Map // channelKey -> when that channel last answered
)

// channelWait returns how long the Plan's channel must be left alone. Upstream asks again on every
// sync once the polling interval has passed; this makes it once an interval. The time is kept in
// memory: a status write would start Jobs again (they are applied once per Plan resourceVersion),
// and asking once more after a restart does no harm.
func (ctl *Controller) channelWait(obj *upgradeapiv1.Plan) time.Duration {
	if asked, ok := channelAsked.Load(channelKey(obj)); ok {
		return upgradeplan.PollingInterval - time.Since(asked.(time.Time))
	}
	return 0
}

// a Plan that is recreated or pointed at another channel asks at once
func channelKey(obj *upgradeapiv1.Plan) string {
	return string(obj.UID) + " " + obj.Spec.Channel
}

// resolveChannel asks the Plan's channel for its latest version. Upstream sets no timeout, and a
// channel that never answers would stop the Plan for good. A request that fails is not counted
// by channelWait, so it is retried with the usual backoff; one that succeeds is repeated after
// the polling interval even if nothing else syncs the Plan.
func (ctl *Controller) resolveChannel(ctx context.Context, obj *upgradeapiv1.Plan) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	latest, err := upgradeplan.ResolveChannel(ctx, obj.Spec.Channel, obj.Status.LatestVersion, ctl.clusterID)
	if err == nil {
		channelAsked.Store(channelKey(obj), time.Now())
		ctl.upgradeFactory.Upgrade().V1().Plan().EnqueueAfter(obj.Namespace, obj.Name, upgradeplan.PollingInterval)
	}
	return latest, err
}

// holdRound reports whether the version just resolved from the Plan's channel must not be adopted:
// see upgradeplan.CheckChannelVersion and upgradeplan.AdoptChannelVersion. The Plan says why, once.
func (ctl *Controller) holdRound(obj *upgradeapiv1.Plan, latest string, jobs batchctlv1.JobCache, nodes corectlv1.NodeCache) (bool, error) {
	if err := upgradeplan.CheckChannelVersion(obj.Spec.Channel, latest); err != nil {
		ctl.note(obj, corev1.EventTypeWarning, "ResolveFailed", fmt.Sprintf("Ignoring what Spec.Channel resolved to: %v", err))
		return true, nil
	}
	// A round has started on the current version once a node carries its hash or has a Job for it,
	// failed or not: a failed first node waits for a person like any other.
	planHash := upgradeapi.LabelPlanName(obj.Name)
	done, err := nodes.List(labels.SelectorFromSet(labels.Set{planHash: obj.Status.LatestHash}))
	if err != nil {
		return false, err
	}
	started, err := jobs.List(obj.Namespace, labels.SelectorFromSet(labels.Set{
		upgradeapi.LabelController: ctl.Name,
		upgradeapi.LabelPlan:       obj.Name,
		planHash:                   obj.Status.LatestHash,
	}))
	if err != nil {
		return false, err
	}
	if upgradeplan.AdoptChannelVersion(obj, latest, complete.IsTrue(obj), len(done), len(started)) {
		return false, nil
	}
	ctl.note(obj, corev1.EventTypeNormal, "Held", fmt.Sprintf("Version %s waits until the round for version %s is complete", latest, obj.Status.LatestVersion))
	return true, nil
}

// note puts a message on the Plan's LatestResolved condition, with an event when it is new.
func (ctl *Controller) note(obj *upgradeapiv1.Plan, eventType, reason, message string) {
	if resolved.GetMessage(obj) != message {
		ctl.recorder.Event(obj, eventType, reason, message)
		resolved.Message(obj, message)
	}
}

// stopped says whether a person stopped the Plan from starting nodes (see upgradeplan.StopReason),
// and which nodes then keep their Jobs: those in progress. A node whose Job failed or is gone is
// not retried while the Plan is stopped.
func (ctl *Controller) stopped(obj *upgradeapiv1.Plan, jobs batchctlv1.JobCache, nodes corectlv1.NodeCache) (string, []string, error) {
	reason := upgradeplan.StopReason(obj)
	if reason == "" {
		return "", obj.Status.Applying, nil
	}
	inProgress, err := ctl.nodesInProgress(obj, jobs, nodes)
	return reason, inProgress, err
}

// stopPlan records that a person stopped the Plan from starting nodes, and that none is in progress.
func (ctl *Controller) stopPlan(obj *upgradeapiv1.Plan, reason string) {
	if complete.GetReason(obj) != reason {
		ctl.recorder.Eventf(obj, corev1.EventTypeNormal, reason, "No Node is started for version %s: %v", obj.Status.LatestVersion, errStopped)
	}
	obj.Status.Applying = nil
	complete.SetError(obj, reason, errStopped)
}
