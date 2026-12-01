package upgrade

import (
	"fmt"
	"strings"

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
