package suite_test

import (
	"context"
	"fmt"
	"slices"
	"sort"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	batchv1 "k8s.io/api/batch/v1"
	v1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	"github.com/rancher/system-upgrade-controller/e2e/framework"
	upgradeapi "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io"
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradejob "github.com/rancher/system-upgrade-controller/pkg/upgrade/job"
	e2epod "k8s.io/kubernetes/test/e2e/framework/pod"
)

// These specs wait on the real clock and cordon nodes, so each one needs a cluster of its own
// with exactly three worker nodes. `make e2e-k3d` runs each label on a separate k3d cluster.
var _ = Describe("Plan Window", Label("window"), func() {
	e2e := framework.New("window")

	const (
		workerCount = 3
		clockFormat = "15:04:05"
		// how long after a Job completes the controller is given to start the next one
		settle = 75 * time.Second
	)
	ctx := context.Background()
	stamp := func(t time.Time) string { return t.UTC().Format(time.RFC3339) }
	now := func() time.Time { return time.Now().UTC().Truncate(time.Second) }

	// a window between two instants today; the window library wraps past midnight by itself
	window := func(start, end time.Time) *upgradeapiv1.TimeWindowSpec {
		return &upgradeapiv1.TimeWindowSpec{
			Days:      []upgradeapiv1.Day{"su", "mo", "tu", "we", "th", "fr", "sa"},
			StartTime: start.UTC().Format(clockFormat),
			EndTime:   end.UTC().Format(clockFormat),
			TimeZone:  "UTC",
		}
	}
	newPlan := func(name, script string) *upgradeapiv1.Plan {
		plan := e2e.NewPlan(name, "library/alpine:3.18", []string{"sh", "-c"}, script)
		plan.Spec.Version = "latest"
		plan.Spec.Concurrency = 1
		plan.Spec.Cordon = true
		plan.Spec.ServiceAccountName = e2e.Namespace.Name
		plan.Spec.NodeSelector = &metav1.LabelSelector{
			MatchExpressions: []metav1.LabelSelectorRequirement{{
				Key:      "node-role.kubernetes.io/control-plane",
				Operator: metav1.LabelSelectorOpDoesNotExist,
			}},
		}
		return plan
	}
	workers := func() []v1.Node {
		list, err := e2e.ClientSet.CoreV1().Nodes().List(ctx, metav1.ListOptions{LabelSelector: "!node-role.kubernetes.io/control-plane"})
		Expect(err).ToNot(HaveOccurred())
		return list.Items
	}
	// Jobs of the plan, oldest first
	planJobs := func(plan *upgradeapiv1.Plan) []batchv1.Job {
		list, err := e2e.ClientSet.BatchV1().Jobs(plan.Namespace).List(ctx, metav1.ListOptions{LabelSelector: upgradeapi.LabelPlan + "=" + plan.Name})
		Expect(err).ToNot(HaveOccurred())
		sort.Slice(list.Items, func(i, j int) bool {
			return list.Items[i].CreationTimestamp.Before(&list.Items[j].CreationTimestamp)
		})
		return list.Items
	}
	jobCount := func(plan *upgradeapiv1.Plan) func() int {
		return func() int { return len(planJobs(plan)) }
	}
	// Waits for the plan to have exactly count started Jobs and returns them, oldest first.
	// Upstream creates every Job paused, deletes it and creates it again unpaused, so the paused copy is not counted.
	waitForJobs := func(plan *upgradeapiv1.Plan, count int, timeout time.Duration, message string) []batchv1.Job {
		var jobs []batchv1.Job
		Eventually(func() []batchv1.Job {
			jobs = nil
			for _, job := range planJobs(plan) {
				if job.Spec.Parallelism == nil || *job.Spec.Parallelism > 0 {
					jobs = append(jobs, job)
				}
			}
			return jobs
		}).WithTimeout(timeout).WithPolling(2*time.Second).Should(HaveLen(count), message)
		return jobs
	}
	// names of the plan's Jobs created after t, with their creation time
	jobsCreatedAfter := func(plan *upgradeapiv1.Plan, t time.Time) func() []string {
		return func() (late []string) {
			for _, job := range planJobs(plan) {
				if job.CreationTimestamp.Time.After(t) {
					late = append(late, fmt.Sprintf("%s created %s", job.Name, stamp(job.CreationTimestamp.Time)))
				}
			}
			return late
		}
	}
	waitForJobComplete := func(plan *upgradeapiv1.Plan, name string, timeout time.Duration) *batchv1.Job {
		var job *batchv1.Job
		Eventually(func() (bool, error) {
			var err error
			job, err = e2e.ClientSet.BatchV1().Jobs(plan.Namespace).Get(ctx, name, metav1.GetOptions{})
			if err != nil {
				return false, err
			}
			Expect(upgradejob.ConditionFailed.IsTrue(job)).To(BeFalse(), "Job %s failed", name)
			return upgradejob.ConditionComplete.IsTrue(job), nil
		}).WithTimeout(timeout).WithPolling(2*time.Second).Should(BeTrue(), "Job %s did not complete", name)
		return job
	}
	planEvents := func(plan *upgradeapiv1.Plan, reason string) func() ([]v1.Event, error) {
		return func() ([]v1.Event, error) {
			list, err := e2e.ClientSet.CoreV1().Events(plan.Namespace).List(ctx, metav1.ListOptions{
				FieldSelector: fmt.Sprintf("involvedObject.kind=Plan,involvedObject.name=%s,reason=%s", plan.Name, reason),
			})
			return list.Items, err
		}
	}
	expectWaiting := func(plan *upgradeapiv1.Plan) {
		Eventually(e2e.GetPlan).WithArguments(plan.Name, metav1.GetOptions{}).WithTimeout(30*time.Second).
			Should(SatisfyAll(
				WithTransform(complete.IsTrue, BeFalse()),
				WithTransform(complete.GetReason, Equal("Waiting")),
			), "Plan should report Waiting, not Complete")
		Eventually(planEvents(plan, "Waiting")).WithTimeout(30*time.Second).ShouldNot(BeEmpty(), "Plan should have a Waiting event")
		waiting, err := e2e.GetPlan(plan.Name, metav1.GetOptions{})
		Expect(err).ToNot(HaveOccurred())
		Expect(waiting.Status.Applying).To(BeEmpty(), "a waiting Plan has no node in progress")
	}
	// the node finished the plan: labelled with the plan hash and schedulable again
	expectUpgraded := func(plan *upgradeapiv1.Plan, nodeName string) {
		Eventually(func() (*v1.Node, error) {
			return e2e.ClientSet.CoreV1().Nodes().Get(ctx, nodeName, metav1.GetOptions{})
		}).WithTimeout(30*time.Second).Should(SatisfyAll(
			WithTransform(func(n *v1.Node) string { return n.Labels[upgradeapi.LabelPlanName(plan.Name)] }, Equal(plan.Status.LatestHash)),
			WithTransform(func(n *v1.Node) bool { return n.Spec.Unschedulable }, BeFalse()),
		), "node %s should be labelled and uncordoned", nodeName)
	}
	// every worker other than the named ones has no Job, no plan label and is not cordoned
	expectUntouched := func(plan *upgradeapiv1.Plan, except ...string) {
		started := map[string]bool{}
		for _, job := range planJobs(plan) {
			started[job.Labels[upgradeapi.LabelNode]] = true
		}
		untouched := 0
		for _, node := range workers() {
			if slices.Contains(except, node.Name) {
				continue
			}
			untouched++
			Expect(started).ToNot(HaveKey(node.Name), "node %s should have no Job", node.Name)
			Expect(node.Labels).ToNot(HaveKey(upgradeapi.LabelPlanName(plan.Name)), "node %s should have no plan label", node.Name)
			Expect(node.Spec.Unschedulable).To(BeFalse(), "node %s should not be cordoned", node.Name)
		}
		Expect(untouched).To(Equal(workerCount - len(except)))
	}
	createPlan := func(plan *upgradeapiv1.Plan) *upgradeapiv1.Plan {
		created, err := e2e.CreatePlan(plan)
		Expect(err).ToNot(HaveOccurred())
		created, err = e2e.WaitForPlanCondition(created.Name, resolved, 30*time.Second)
		Expect(err).ToNot(HaveOccurred())
		Expect(resolved.IsTrue(created)).To(BeTrue())
		Expect(created.Status.LatestHash).ToNot(BeEmpty())
		return created
	}

	BeforeEach(func() {
		Expect(workers()).To(HaveLen(workerCount), "these specs need a cluster with exactly %d worker nodes; run them with `make e2e-k3d`", workerCount)
	})
	AfterEach(CollectLogsOnFailure(e2e))

	It("does not start any node before the window opens", Label("start-gate"), func() {
		start := now().Add(40 * time.Second)
		end := start.Add(3 * time.Minute)
		By(fmt.Sprintf("creating a Plan at %s whose window opens at %s and closes at %s", stamp(time.Now()), stamp(start), stamp(end)))
		spec := newPlan("start-gate-", "sleep 60")
		spec.Spec.Window = window(start, end)
		plan := createPlan(spec)

		expectWaiting(plan)
		Expect(time.Now().Before(start)).To(BeTrue(), "the Plan took too long to report Waiting; the window is already open")
		By(fmt.Sprintf("checking that no Job exists until the window opens at %s", stamp(start)))
		Consistently(jobCount(plan)).WithTimeout(time.Until(start)).WithPolling(2*time.Second).
			Should(BeZero(), "a Job was created before the window opened at %s", stamp(start))

		By(fmt.Sprintf("waiting for the first Job, which the controller creates within a minute of %s", stamp(start)))
		first := waitForJobs(plan, 1, time.Until(start)+90*time.Second, "no Job was created after the window opened")[0]
		By(fmt.Sprintf("Job %s was created at %s", first.Name, stamp(first.CreationTimestamp.Time)))
		Expect(first.CreationTimestamp.Time).To(BeTemporally(">=", start), "the first Job was created before the window opened")
		Expect(first.CreationTimestamp.Time).To(BeTemporally("<=", end))
	})

	It("starts no node after the window closes, and resumes in the next window", Label("per-node-gate"), func() {
		start := now().Add(-2 * time.Minute)
		end := now().Add(time.Minute)
		By(fmt.Sprintf("creating a Plan at %s whose window is already open and closes at %s", stamp(time.Now()), stamp(end)))
		spec := newPlan("per-node-gate-", "sleep 60")
		spec.Spec.Window = window(start, end)
		plan := createPlan(spec)

		By("waiting for the first Job, which outlives the window because it sleeps for 60 seconds")
		first := waitForJobs(plan, 1, time.Until(end), "no Job was created inside the window")[0]
		firstNode := first.Labels[upgradeapi.LabelNode]
		By(fmt.Sprintf("Job %s was created at %s on node %s", first.Name, stamp(first.CreationTimestamp.Time), firstNode))
		Expect(first.CreationTimestamp.Time).To(BeTemporally("<=", end))

		first = *waitForJobComplete(plan, first.Name, 4*time.Minute)
		By(fmt.Sprintf("Job %s completed at %s, after the window closed at %s", first.Name, stamp(first.Status.CompletionTime.Time), stamp(end)))
		Expect(first.Status.CompletionTime.Time).To(BeTemporally(">", end), "the Job was meant to still be running when the window closed")
		expectUpgraded(plan, firstNode)

		// This is the assertion that fails on unmodified upstream, which starts the next node here.
		By(fmt.Sprintf("checking for %s that no node is started now that the window is closed", settle))
		Consistently(jobsCreatedAfter(plan, end)).WithTimeout(settle).WithPolling(2*time.Second).
			Should(BeEmpty(), "REGRESSION: a Job was created after the window closed at %s", stamp(end))
		Expect(planJobs(plan)).To(HaveLen(1))
		expectWaiting(plan)
		expectUntouched(plan, firstNode)

		reopen := now().Add(20 * time.Second)
		By(fmt.Sprintf("moving the window so that it reopens at %s", stamp(reopen)))
		Eventually(func() error {
			latest, err := e2e.GetPlan(plan.Name, metav1.GetOptions{})
			if err != nil {
				return err
			}
			latest.Spec.Window = window(reopen, reopen.Add(15*time.Minute))
			_, err = e2e.UpdatePlan(latest)
			return err
		}).WithTimeout(10 * time.Second).Should(Succeed())
		Consistently(jobCount(plan)).WithTimeout(time.Until(reopen)).WithPolling(2*time.Second).
			Should(Equal(1), "a Job was created before the window reopened at %s", stamp(reopen))

		By("waiting for the remaining nodes to be upgraded and the Plan to complete")
		Eventually(e2e.GetPlan).WithArguments(plan.Name, metav1.GetOptions{}).WithTimeout(6*time.Minute).WithPolling(5*time.Second).
			Should(WithTransform(complete.IsTrue, BeTrue()), "Plan did not complete in the reopened window")
		jobs := planJobs(plan)
		Expect(jobs).To(HaveLen(workerCount))
		for _, job := range jobs[1:] {
			By(fmt.Sprintf("Job %s was created at %s", job.Name, stamp(job.CreationTimestamp.Time)))
			Expect(job.CreationTimestamp.Time).To(BeTemporally(">=", reopen), "Job %s was created before the window reopened", job.Name)
		}
		for _, node := range workers() {
			expectUpgraded(plan, node.Name)
		}
	})

	It("lets an in-progress node retry a failed Job after the window closes", Label("failure-retry"), func() {
		start := now().Add(-2 * time.Minute)
		end := now().Add(time.Minute)
		failAt := end.Add(-5 * time.Second)
		By(fmt.Sprintf("creating a Plan at %s whose first pod fails at %s, just before the window closes at %s", stamp(time.Now()), stamp(failAt), stamp(end)))
		// The first pod on a node leaves a marker on the host and fails; the retry finds the marker and succeeds.
		spec := newPlan("failure-retry-", fmt.Sprintf(
			`m=/host/tmp/$SYSTEM_UPGRADE_PLAN_NAME; if [ -e "$m" ]; then sleep 15; exit 0; fi; mkdir -p /host/tmp; touch "$m"; while [ "$(date +%%s)" -lt %d ]; do sleep 1; done; exit 1`,
			failAt.Unix()))
		spec.Spec.Window = window(start, end)
		plan := createPlan(spec)

		first := waitForJobs(plan, 1, time.Until(failAt), "no Job was created inside the window")[0]
		node := first.Labels[upgradeapi.LabelNode]
		By(fmt.Sprintf("Job %s was created at %s on node %s", first.Name, stamp(first.CreationTimestamp.Time), node))

		By("waiting for the retry pod")
		var pods []v1.Pod
		Eventually(func() ([]v1.Pod, error) {
			list, err := e2e.ClientSet.CoreV1().Pods(plan.Namespace).List(ctx, metav1.ListOptions{LabelSelector: "job-name=" + first.Name})
			pods = list.Items
			return pods, err
		}).WithTimeout(time.Until(end)+time.Minute).WithPolling(2*time.Second).Should(HaveLen(2), "the failed pod was not retried")
		sort.Slice(pods, func(i, j int) bool { return pods[i].CreationTimestamp.Before(&pods[j].CreationTimestamp) })
		Expect(pods[0].Status.ContainerStatuses).To(HaveLen(1))
		terminated := pods[0].Status.ContainerStatuses[0].State.Terminated
		Expect(terminated).ToNot(BeNil(), "the first pod should have terminated")
		By(fmt.Sprintf("the first pod failed at %s and the retry pod was created at %s", stamp(terminated.FinishedAt.Time), stamp(pods[1].CreationTimestamp.Time)))
		Expect(terminated.ExitCode).To(BeNumerically("==", 1))
		Expect(terminated.FinishedAt.Time).To(BeTemporally("<=", end), "the first pod should fail before the window closes")
		Expect(pods[1].CreationTimestamp.Time).To(BeTemporally(">", end), "the retry pod should be created after the window closes")

		cordoned, err := e2e.ClientSet.CoreV1().Nodes().Get(ctx, node, metav1.GetOptions{})
		Expect(err).ToNot(HaveOccurred())
		Expect(cordoned.Spec.Unschedulable).To(BeTrue(), "node %s should stay cordoned while its Job retries", node)

		done := waitForJobComplete(plan, first.Name, 3*time.Minute)
		Expect(done.UID).To(Equal(first.UID), "the Job must be retried, not replaced")
		Expect(done.Status.Failed).To(BeNumerically("==", 1))
		Expect(done.Status.Succeeded).To(BeNumerically("==", 1))
		expectUpgraded(plan, node)

		expectWaiting(plan)
		Expect(planEvents(plan, "JobFailed")()).To(BeEmpty())
		Expect(planJobs(plan)).To(HaveLen(1))
		expectUntouched(plan, node)

		// The node that just finished needs the new version too, but it must wait like any other node.
		changed := now()
		By(fmt.Sprintf("changing the Plan's version at %s, while it waits, and checking for %s that no node is started", stamp(changed), settle))
		Eventually(func() error {
			latest, err := e2e.GetPlan(plan.Name, metav1.GetOptions{})
			if err != nil {
				return err
			}
			latest.Spec.Version = "3.18"
			_, err = e2e.UpdatePlan(latest)
			return err
		}).WithTimeout(10 * time.Second).Should(Succeed())
		Eventually(e2e.GetPlan).WithArguments(plan.Name, metav1.GetOptions{}).WithTimeout(30*time.Second).
			Should(WithTransform(func(p *upgradeapiv1.Plan) string { return p.Status.LatestHash }, Not(Equal(plan.Status.LatestHash))),
				"the version change should give the Plan a new hash")
		Consistently(jobsCreatedAfter(plan, changed.Add(-time.Second))).WithTimeout(settle).WithPolling(2*time.Second).
			Should(BeEmpty(), "a Job was created outside the window after the Plan's version changed")
		expectWaiting(plan)
	})

	It("starts a held-back node within a minute of the window reopening, while another node is still running", Label("held-back"), func() {
		closes := now().Add(45 * time.Second)
		reopens := closes.Add(75 * time.Second)
		By(fmt.Sprintf("creating a Plan with concurrency 2 at %s whose window closes at %s and reopens at %s", stamp(time.Now()), stamp(closes), stamp(reopens)))
		// Each pod runs until the spec tells it to finish, so the spec decides which node is still in progress.
		spec := newPlan("held-back-", "while [ ! -e /tmp/finish ]; do sleep 1; done")
		spec.Spec.Concurrency = 2
		// a start time later than the end time: open now, closed from the end until the start, then open again
		spec.Spec.Window = window(reopens, closes)
		plan := createPlan(spec)
		finish := func(job batchv1.Job) {
			Eventually(func() error {
				pods, err := e2e.ClientSet.CoreV1().Pods(plan.Namespace).List(ctx, metav1.ListOptions{LabelSelector: "job-name=" + job.Name})
				if err != nil {
					return err
				}
				if len(pods.Items) != 1 {
					return fmt.Errorf("Job %s has %d pods", job.Name, len(pods.Items))
				}
				_, _, err = e2epod.ExecCommandInContainerWithFullOutput(&e2e.Framework, pods.Items[0].Name, "upgrade", "touch", "/tmp/finish")
				return err
			}).WithTimeout(time.Minute).WithPolling(2*time.Second).Should(Succeed(), "could not tell the pod of Job %s to finish", job.Name)
		}

		jobs := waitForJobs(plan, 2, time.Until(closes), "two Jobs should start inside the window")
		first, second := jobs[0], jobs[1]
		firstNode, secondNode := first.Labels[upgradeapi.LabelNode], second.Labels[upgradeapi.LabelNode]
		By(fmt.Sprintf("Jobs were created on nodes %s and %s; waiting for the window to close at %s", firstNode, secondNode, stamp(closes)))
		Eventually(func() bool { return time.Now().After(closes.Add(time.Second)) }).WithTimeout(time.Until(closes) + 5*time.Second).Should(BeTrue())

		By(fmt.Sprintf("finishing node %s and checking that the third node is held back until %s", firstNode, stamp(reopens)))
		finish(first)
		waitForJobComplete(plan, first.Name, time.Minute)
		expectUpgraded(plan, firstNode)
		Eventually(e2e.GetPlan).WithArguments(plan.Name, metav1.GetOptions{}).WithTimeout(15*time.Second).Should(SatisfyAll(
			WithTransform(func(p *upgradeapiv1.Plan) []string { return p.Status.Applying }, Equal([]string{secondNode})),
			WithTransform(complete.GetReason, Equal("SyncJob")),
		), "only the node still in progress is applying, and a Plan with a node in progress is not Waiting")
		expectUntouched(plan, firstNode, secondNode)
		Consistently(jobCount(plan)).WithTimeout(time.Until(reopens)).WithPolling(2*time.Second).
			Should(Equal(2), "a Job was created before the window reopened at %s", stamp(reopens))

		// The second node's Job does not change while its pod runs, so the controller's own re-check is what
		// normally starts the third node. (A node status update also triggers a Plan pass, but those are minutes apart.)
		By(fmt.Sprintf("waiting for the third node to start within a minute of %s, while node %s is still running", stamp(reopens), secondNode))
		third := waitForJobs(plan, 3, time.Until(reopens)+75*time.Second,
			fmt.Sprintf("the held-back node was not started after the window reopened at %s", stamp(reopens)))[2]
		By(fmt.Sprintf("Job %s was created at %s", third.Name, stamp(third.CreationTimestamp.Time)))
		Expect(third.CreationTimestamp.Time).To(BeTemporally(">=", reopens), "the third Job was created before the window reopened")
		running, err := e2e.ClientSet.BatchV1().Jobs(plan.Namespace).Get(ctx, second.Name, metav1.GetOptions{})
		Expect(err).ToNot(HaveOccurred())
		Expect(upgradejob.ConditionComplete.IsTrue(running)).To(BeFalse(), "the second node was meant to still be running")

		By("finishing the remaining nodes")
		finish(second)
		finish(third)
		Eventually(e2e.GetPlan).WithArguments(plan.Name, metav1.GetOptions{}).WithTimeout(3*time.Minute).WithPolling(5*time.Second).
			Should(WithTransform(complete.IsTrue, BeTrue()), "Plan did not complete")
		for _, node := range workers() {
			expectUpgraded(plan, node.Name)
		}
	})

	It("rolls through every node without waiting when no window is set", Label("no-window"), func() {
		By(fmt.Sprintf("creating a Plan without a window at %s", stamp(time.Now())))
		plan := createPlan(newPlan("no-window-", "sleep 60"))

		Eventually(e2e.GetPlan).WithArguments(plan.Name, metav1.GetOptions{}).WithTimeout(8*time.Minute).WithPolling(5*time.Second).
			Should(WithTransform(complete.IsTrue, BeTrue()), "Plan did not complete")
		jobs := planJobs(plan)
		Expect(jobs).To(HaveLen(workerCount))
		for i, job := range jobs {
			By(fmt.Sprintf("Job %s was created at %s and completed at %s", job.Name, stamp(job.CreationTimestamp.Time), stamp(job.Status.CompletionTime.Time)))
			if i > 0 {
				Expect(job.CreationTimestamp.Time).To(BeTemporally("~", jobs[i-1].Status.CompletionTime.Time, 30*time.Second),
					"Job %s should start right after the previous one completes", job.Name)
			}
		}
		Expect(planEvents(plan, "Waiting")()).To(BeEmpty(), "a Plan without a window should never wait")
		for _, node := range workers() {
			expectUpgraded(plan, node.Name)
		}
	})
})
