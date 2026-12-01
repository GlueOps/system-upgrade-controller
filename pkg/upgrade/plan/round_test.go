package plan_test

import (
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradeplan "github.com/rancher/system-upgrade-controller/pkg/upgrade/plan"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

var _ = Describe("Rounds", func() {
	plan := func(version string, annotations map[string]string) *upgradeapiv1.Plan {
		p := &upgradeapiv1.Plan{ObjectMeta: metav1.ObjectMeta{Name: "p", Annotations: annotations}}
		p.Status.LatestVersion = version
		return p
	}
	abandon := func(version string) map[string]string {
		return map[string]string{upgradeplan.AnnotationAbandonRound: version}
	}

	DescribeTable("AdoptChannelVersion keeps a round on one version",
		func(p *upgradeapiv1.Plan, latest string, roundComplete, want bool) {
			Expect(upgradeplan.AdoptChannelVersion(p, latest, roundComplete)).To(Equal(want))
		},
		Entry("a Plan without a version yet takes the first one", plan("", nil), "v1", false, true),
		Entry("the same version again", plan("v1", nil), "v1", false, true),
		Entry("a new version, round complete", plan("v1", nil), "v2", true, true),
		Entry("a new version, round not complete: wait", plan("v1", nil), "v2", false, false),
		Entry("a new version, round abandoned", plan("v1", abandon("v1")), "v2", false, true),
		Entry("a new version, an earlier round was abandoned: wait", plan("v2", abandon("v1")), "v3", false, false),
		Entry("an empty abandon mark on a Plan without a version means nothing", plan("", abandon("")), "v1", false, true),
	)

	DescribeTable("Stopped",
		func(annotations map[string]string, want string) {
			Expect(upgradeplan.Stopped(plan("v1", annotations))).To(Equal(want))
		},
		Entry("no annotations", nil, ""),
		Entry("paused", map[string]string{upgradeplan.AnnotationPause: "true"}, "Paused"),
		Entry("pause set to false", map[string]string{upgradeplan.AnnotationPause: "false"}, ""),
		Entry("pause left empty", map[string]string{upgradeplan.AnnotationPause: ""}, ""),
		Entry("this round abandoned", abandon("v1"), "Abandoned"),
		Entry("an earlier round abandoned", abandon("v0"), ""),
		Entry("paused and abandoned", map[string]string{upgradeplan.AnnotationPause: "true", upgradeplan.AnnotationAbandonRound: "v1"}, "Paused"),
	)
})
