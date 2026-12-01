package upgrade

import (
	"errors"
	"fmt"
	"strings"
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

const heldMessage = "Holding a new version or Secret"

// holdLatest reports whether the Plan's version and hash must stay as they are for now, because
// a node is in the middle of being upgraded: see upgradeplan.NodesInProgress. It decides from the
// Plan, its Jobs and the nodes alone, so a controller restart changes nothing.
func (ctl *Controller) holdLatest(obj *upgradeapiv1.Plan, jobs batchctlv1.JobCache, nodes corectlv1.NodeCache, secrets corectlv1.SecretCache) (bool, error) {
	inProgress, err := ctl.nodesInProgress(obj, jobs, nodes)
	if err != nil {
		return false, err
	}

	// Say what is being held back, once, when it can be told without asking a channel.
	message := ""
	if len(inProgress) > 0 {
		pending := obj.DeepCopy()
		if obj.Spec.Version != "" {
			pending.Status.LatestVersion = upgradeplan.MungeVersion(obj.Spec.Version)
		}
		if digest, err := upgradeplan.DigestStatus(pending, secrets); err == nil && digest.LatestHash != obj.Status.LatestHash {
			message = fmt.Sprintf("%s until Node %s is done with version %s",
				heldMessage, strings.Join(inProgress, ","), obj.Status.LatestVersion)
		}
	}
	if current := resolved.GetMessage(obj); current != message && (message != "" || strings.HasPrefix(current, heldMessage)) {
		if message != "" {
			ctl.recorder.Event(obj, corev1.EventTypeNormal, "Held", message)
		}
		resolved.Message(obj, message)
	}
	return len(inProgress) > 0, nil
}

func (ctl *Controller) nodesInProgress(obj *upgradeapiv1.Plan, jobs batchctlv1.JobCache, nodes corectlv1.NodeCache) ([]string, error) {
	if len(obj.Status.Applying) == 0 {
		return nil, nil
	}
	planJobs, err := jobs.List(obj.Namespace, labels.SelectorFromSet(labels.Set{
		upgradeapi.LabelController: ctl.Name,
		upgradeapi.LabelPlan:       obj.Name,
	}))
	if err != nil {
		return nil, err
	}
	allNodes, err := nodes.List(labels.Everything())
	if err != nil {
		return nil, err
	}
	return upgradeplan.NodesInProgress(obj, planJobs, allNodes), nil
}

var errStopped = errors.New("the Plan is marked with " + upgradeplan.AnnotationPause + " or " + upgradeplan.AnnotationAbandonRound)

const channelTimeout = 30 * time.Second

var channelAsked sync.Map // Plan UID -> when its channel was last asked

// holdRound reports whether the version just resolved from the Plan's channel must not be adopted:
// see upgradeplan.CheckChannelVersion and upgradeplan.AdoptChannelVersion. The Plan says why, once.
func (ctl *Controller) holdRound(obj *upgradeapiv1.Plan, latest string, nodes corectlv1.NodeCache) (bool, error) {
	reason, eventType := "Held", corev1.EventTypeNormal
	message := fmt.Sprintf("Version %s waits until the round for version %s is complete", latest, obj.Status.LatestVersion)
	if err := upgradeplan.CheckChannelVersion(obj.Spec.Channel, latest); err != nil {
		reason, eventType = "ResolveFailed", corev1.EventTypeWarning
		message = fmt.Sprintf("Ignoring what Spec.Channel resolved to: %v", err)
	} else {
		done, err := nodes.List(labels.SelectorFromSet(labels.Set{upgradeapi.LabelPlanName(obj.Name): obj.Status.LatestHash}))
		if err != nil {
			return false, err
		}
		if upgradeplan.AdoptChannelVersion(obj, latest, complete.IsTrue(obj), len(done)) {
			return false, nil
		}
	}
	if resolved.GetMessage(obj) != message {
		ctl.recorder.Event(obj, eventType, reason, message)
		resolved.Message(obj, message)
	}
	return true, nil
}

// channelWait returns how long the Plan's channel must be left alone, and none when it may be
// asked now, which it then counts as asked. It is kept in memory: a status write here would start
// Jobs again (they are applied once per Plan resourceVersion), and asking once more after a
// restart does no harm.
func (ctl *Controller) channelWait(obj *upgradeapiv1.Plan) time.Duration {
	key, now := obj.UID, time.Now()
	if asked, ok := channelAsked.Load(key); ok {
		if wait := upgradeplan.PollingInterval - now.Sub(asked.(time.Time)); wait > 0 {
			return wait
		}
	}
	channelAsked.Store(key, now)
	return 0
}

// stopped says whether a person stopped the Plan from starting nodes (see upgradeplan.Stopped), and
// which nodes then keep their Jobs: those in progress. A node whose Job failed or is gone is not
// retried while the Plan is stopped.
func (ctl *Controller) stopped(obj *upgradeapiv1.Plan, jobs batchctlv1.JobCache, nodes corectlv1.NodeCache) (string, []string, error) {
	reason := upgradeplan.Stopped(obj)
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
