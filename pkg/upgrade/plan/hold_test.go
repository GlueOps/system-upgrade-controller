package plan_test

import (
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	upgradeapi "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io"
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradeplan "github.com/rancher/system-upgrade-controller/pkg/upgrade/plan"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

var _ = Describe("NodesInProgress", func() {
	node := func(name, hostname string) *corev1.Node {
		return &corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{corev1.LabelHostname: hostname}}}
	}
	nodes := []*corev1.Node{node("a", "a"), node("b", "b"), node("c.example.com", "c")}

	job := func(nodeName string, conditions ...batchv1.JobConditionType) *batchv1.Job {
		j := &batchv1.Job{ObjectMeta: metav1.ObjectMeta{
			Name:   "apply-on-" + nodeName,
			Labels: map[string]string{upgradeapi.LabelNode: nodeName, upgradeapi.LabelPlanName("p"): "hash"},
		}}
		for _, condition := range conditions {
			j.Status.Conditions = append(j.Status.Conditions, batchv1.JobCondition{Type: condition, Status: corev1.ConditionTrue})
		}
		return j
	}
	deleting := func(j *batchv1.Job) *batchv1.Job {
		now := metav1.Now()
		j.DeletionTimestamp = &now
		return j
	}
	earlier := func(j *batchv1.Job) *batchv1.Job {
		j.Labels[upgradeapi.LabelPlanName("p")] = "earlier-hash"
		return j
	}
	notFailed := func(j *batchv1.Job) *batchv1.Job {
		j.Status.Conditions = []batchv1.JobCondition{{Type: batchv1.JobFailed, Status: corev1.ConditionFalse}}
		return j
	}

	DescribeTable("finds the nodes a new version would interrupt",
		func(applying []string, jobs []*batchv1.Job, want []string) {
			plan := &upgradeapiv1.Plan{ObjectMeta: metav1.ObjectMeta{Name: "p"}}
			plan.Status.Applying = applying
			plan.Status.LatestHash = "hash"
			Expect(upgradeplan.NodesInProgress(plan, jobs, nodes)).To(Equal(want))
		},
		Entry("nothing applying", nil, []*batchv1.Job{job("a")}, nil),
		Entry("applying with a running Job", []string{"a"}, []*batchv1.Job{job("a")}, []string{"a"}),
		Entry("applying with a paused or pending Job", []string{"a"}, []*batchv1.Job{notFailed(job("a"))}, []string{"a"}),
		// until the node leaves applying it still has to be labelled and uncordoned
		Entry("applying with a completed Job", []string{"a"}, []*batchv1.Job{job("a", batchv1.JobComplete)}, []string{"a"}),

		Entry("applying with a failed Job: a new version is how it recovers", []string{"a"}, []*batchv1.Job{job("a", batchv1.JobFailed)}, nil),
		Entry("applying with no Job at all", []string{"a"}, nil, nil),
		Entry("applying with a Job that is being deleted", []string{"a"}, []*batchv1.Job{deleting(job("a"))}, nil),
		Entry("a Job for a node that is not applying", []string{"a"}, []*batchv1.Job{job("b")}, nil),

		Entry("concurrency 2, one failed and one running: the running one counts",
			[]string{"a", "b"}, []*batchv1.Job{job("a", batchv1.JobFailed), job("b")}, []string{"b"}),
		Entry("concurrency 2, both running, sorted", []string{"b", "a"}, []*batchv1.Job{job("b"), job("a")}, []string{"a", "b"}),
		Entry("a failed Job and its replacement on the same node", []string{"a"}, []*batchv1.Job{job("a", batchv1.JobFailed), job("a")}, []string{"a"}),
		Entry("a completed Job from an earlier hash beside the failed current one", []string{"a"},
			[]*batchv1.Job{earlier(job("a", batchv1.JobComplete)), job("a", batchv1.JobFailed)}, nil),
		Entry("only a Job from an earlier hash", []string{"a"}, []*batchv1.Job{earlier(job("a"))}, nil),

		Entry("applying holds hostnames, Jobs name nodes", []string{"c"}, []*batchv1.Job{job("c.example.com")}, []string{"c"}),
		Entry("a Job for a node that no longer exists", []string{"gone"}, []*batchv1.Job{job("gone")}, []string{"gone"}),
	)
})
