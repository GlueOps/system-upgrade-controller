package plan_test

import (
	"strings"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradeplan "github.com/rancher/system-upgrade-controller/pkg/upgrade/plan"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

var _ = Describe("Rounds", func() {
	plan := func(version string, annotations map[string]string, applying ...string) *upgradeapiv1.Plan {
		p := &upgradeapiv1.Plan{ObjectMeta: metav1.ObjectMeta{Name: "p", Annotations: annotations}}
		p.Status.LatestVersion = version
		p.Status.Applying = applying
		return p
	}
	abandon := func(version string) map[string]string {
		return map[string]string{upgradeplan.AnnotationAbandonRound: version}
	}
	pause := func(value string) map[string]string {
		return map[string]string{upgradeplan.AnnotationPause: value}
	}

	DescribeTable("AdoptChannelVersion keeps a round on one version",
		func(p *upgradeapiv1.Plan, latest string, roundComplete bool, nodesDone, jobs int, want bool) {
			Expect(upgradeplan.AdoptChannelVersion(p, latest, roundComplete, nodesDone, jobs)).To(Equal(want))
		},
		Entry("a Plan without a version yet takes the first one", plan("", nil), "v1", false, 0, 0, true),
		Entry("the same version again", plan("v1", nil, "a"), "v1", false, 1, 1, true),
		Entry("a new version, round complete", plan("v1", nil), "v2", true, 3, 3, true),
		Entry("a new version, a node in progress: wait", plan("v1", nil, "a"), "v2", false, 0, 1, false),
		Entry("a new version, a node failed and still applying: wait for a person", plan("v1", nil, "a"), "v2", false, 2, 3, false),
		Entry("a new version, between nodes or windows with a node done: wait", plan("v1", nil), "v2", false, 1, 0, false),
		Entry("a new version, the only node so far failed and a pause took it out of applying: its Job still counts", plan("v1", nil), "v2", false, 0, 1, false),
		Entry("a new version, no node has started on the current one: it is superseded", plan("v1", nil), "v2", false, 0, 0, true),
		Entry("a new version, round abandoned", plan("v1", abandon("v1"), "a"), "v2", false, 1, 1, true),
		Entry("a new version, an earlier round was abandoned: wait", plan("v2", abandon("v1"), "a"), "v3", false, 1, 1, false),
		Entry("an empty abandon mark on a Plan without a version means nothing", plan("", abandon("")), "v1", false, 0, 0, true),
	)

	DescribeTable("StopReason",
		func(p *upgradeapiv1.Plan, want string) {
			Expect(upgradeplan.StopReason(p)).To(Equal(want))
		},
		Entry("no annotations", plan("v1", nil), ""),
		Entry("paused", plan("v1", pause("true")), "Paused"),
		Entry("pause set to false", plan("v1", pause("false")), ""),
		Entry("pause with a mistyped value still pauses", plan("v1", pause("ture")), "Paused"),
		Entry("pause left empty still pauses", plan("v1", pause("")), "Paused"),
		Entry("this round abandoned", plan("v1", abandon("v1")), "Abandoned"),
		Entry("an earlier round abandoned", plan("v1", abandon("v0")), ""),
		Entry("an empty abandon mark on a Plan without a version", plan("", abandon("")), ""),
		Entry("paused and abandoned", plan("v1", map[string]string{upgradeplan.AnnotationPause: "true", upgradeplan.AnnotationAbandonRound: "v1"}), "Paused"),
	)

	DescribeTable("CheckChannelVersion refuses what is not a version",
		func(channel, version string, ok bool) {
			err := upgradeplan.CheckChannelVersion(channel, version)
			if ok {
				Expect(err).ToNot(HaveOccurred())
			} else {
				Expect(err).To(HaveOccurred())
			}
		},
		Entry("a release tag", "https://github.com/acme/channel/releases/latest", "2026-12-01", true),
		Entry("a k3s version after munging", "https://update.k3s.io/v1-release/channels/stable", "v1.30.1-k3s1", true),
		Entry("a repository without releases", "https://github.com/acme/channel/releases/latest", "releases", false),
		Entry("a renamed repository, or any answer that is not a redirect", "https://github.com/acme/channel/releases/latest", "latest", false),
		Entry("a redirect to the repository", "https://github.com/acme/channel/releases/latest", "channel", false),
		Entry("a redirect to the root", "https://github.com/acme/channel/releases/latest", "/", false),
		Entry("nothing", "https://github.com/acme/channel/releases/latest", "", false),
		Entry("too long for a label", "https://github.com/acme/channel/releases/latest", strings.Repeat("v", 64), false),
		Entry("characters a label cannot hold", "https://github.com/acme/channel/releases/latest", "v1 beta", false),
	)
})
