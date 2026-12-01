package plan

import (
	"slices"

	upgradeapi "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io"
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradenode "github.com/rancher/system-upgrade-controller/pkg/upgrade/node"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
)

// NodesInProgress returns the hostnames in applying that have a Job for the Plan's current hash
// which has not failed. While it returns any, the Plan's version and hash must not change: a new version
// makes the controller delete the Job, whatever it is doing on the node.
//
// A node whose Job failed, or which has no Job, is not in progress: nothing is running there, and
// a new version is how such a node gets going again. A Job that completed still counts until its
// node leaves applying, so that the node is labelled and uncordoned for the version it ran. A Job
// left over from an earlier hash is ignored: it stays around until its TTL and says nothing about now.
func NodesInProgress(plan *upgradeapiv1.Plan, jobs []*batchv1.Job, nodes []*corev1.Node) []string {
	applying := plan.Status.Applying
	hostnames := map[string]string{}
	for _, node := range nodes {
		hostnames[node.Name] = upgradenode.Hostname(node)
	}
	var inProgress []string
	for _, job := range jobs {
		if job.DeletionTimestamp != nil || jobFailed(job) || job.Labels[upgradeapi.LabelPlanName(plan.Name)] != plan.Status.LatestHash {
			continue
		}
		nodeName := job.Labels[upgradeapi.LabelNode]
		hostname, ok := hostnames[nodeName]
		if !ok {
			hostname = nodeName
		}
		if slices.Contains(applying, hostname) && !slices.Contains(inProgress, hostname) {
			inProgress = append(inProgress, hostname)
		}
	}
	slices.Sort(inProgress)
	return inProgress
}

func jobFailed(job *batchv1.Job) bool {
	for _, condition := range job.Status.Conditions {
		if condition.Type == batchv1.JobFailed && condition.Status == corev1.ConditionTrue {
			return true
		}
	}
	return false
}
