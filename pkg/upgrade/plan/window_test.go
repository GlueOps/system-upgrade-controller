package plan_test

import (
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradeplan "github.com/rancher/system-upgrade-controller/pkg/upgrade/plan"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

var _ = Describe("FilterNodesForWindow", func() {
	allDays := []upgradeapiv1.Day{"su", "mo", "tu", "we", "th", "fr", "sa"}
	// 10:00:00 - 11:00:00 UTC, every day
	utcWindow := &upgradeapiv1.TimeWindowSpec{Days: allDays, StartTime: "10:00:00", EndTime: "11:00:00", TimeZone: "UTC"}
	// 22:00:00 - 23:00:00 New York time, which is 03:00 - 04:00 UTC in January
	nyWindow := &upgradeapiv1.TimeWindowSpec{Days: allDays, StartTime: "22:00:00", EndTime: "23:00:00", TimeZone: "America/New_York"}

	at := func(hour, minute, second int) time.Time {
		return time.Date(2026, time.January, 14, hour, minute, second, 0, time.UTC)
	}
	inside, outside := at(10, 30, 0), at(12, 0, 0)

	nodes := func(names ...string) []*corev1.Node {
		list := make([]*corev1.Node, len(names))
		for i, name := range names {
			list[i] = &corev1.Node{ObjectMeta: metav1.ObjectMeta{
				Name:   name,
				Labels: map[string]string{corev1.LabelHostname: name},
			}}
		}
		return list
	}
	names := func(list []*corev1.Node) []string {
		out := []string{}
		for _, node := range list {
			out = append(out, node.Name)
		}
		return out
	}

	DescribeTable("a paused Plan is gated as if outside its window",
		func(window *upgradeapiv1.TimeWindowSpec, applying, selected, wantKept []string, wantDecision upgradeplan.WindowDecision) {
			kept, decision := upgradeplan.FilterNodesForWindow(window, true, applying, nodes(selected...), inside)
			Expect(decision).To(Equal(wantDecision))
			Expect(names(kept)).To(Equal(wantKept))
		},
		Entry("no window, nothing applying: wait", nil, []string{}, []string{"a", "b"}, []string{}, upgradeplan.WindowWait),
		Entry("inside the window, nothing applying: wait", utcWindow, []string{}, []string{"a"}, []string{}, upgradeplan.WindowWait),
		Entry("inside the window, a node applying: only that node is kept", utcWindow, []string{"a"}, []string{"a", "b"}, []string{"a"}, upgradeplan.WindowProceed),
		Entry("nothing selected: complete", nil, []string{}, []string{}, []string{}, upgradeplan.WindowComplete),
	)

	DescribeTable("gates node starts on the window",
		func(window *upgradeapiv1.TimeWindowSpec, now time.Time, applying, selected, wantKept []string, wantDecision upgradeplan.WindowDecision) {
			kept, decision := upgradeplan.FilterNodesForWindow(window, false, applying, nodes(selected...), now)
			Expect(decision).To(Equal(wantDecision))
			Expect(names(kept)).To(Equal(wantKept))
		},
		Entry("no window: all selected nodes kept",
			nil, outside, []string{}, []string{"a", "b"}, []string{"a", "b"}, upgradeplan.WindowProceed),
		Entry("no window, a node applying: all selected nodes kept",
			nil, outside, []string{"a"}, []string{"a", "b"}, []string{"a", "b"}, upgradeplan.WindowProceed),

		Entry("inside, nothing applying: all selected nodes kept",
			utcWindow, inside, []string{}, []string{"a"}, []string{"a"}, upgradeplan.WindowProceed),
		Entry("inside, a node applying: all selected nodes kept",
			utcWindow, inside, []string{"a"}, []string{"a", "b"}, []string{"a", "b"}, upgradeplan.WindowProceed),

		Entry("outside, nothing applying, nodes selected: wait",
			utcWindow, outside, []string{}, []string{"a"}, []string{}, upgradeplan.WindowWait),

		Entry("outside, the selected node is applying: kept",
			utcWindow, outside, []string{"a"}, []string{"a"}, []string{"a"}, upgradeplan.WindowProceed),

		// the bug in upstream: "a" just finished and is still in Status.Applying, so "b" used to start
		Entry("outside, applying node no longer selected and a new node selected: wait",
			utcWindow, outside, []string{"a"}, []string{"b"}, []string{}, upgradeplan.WindowWait),

		Entry("outside, no nodes selected: complete, not wait",
			utcWindow, outside, []string{}, []string{}, []string{}, upgradeplan.WindowComplete),
		Entry("outside, no nodes selected, stale applying: complete, not wait",
			utcWindow, outside, []string{"a"}, []string{}, []string{}, upgradeplan.WindowComplete),
		Entry("no window, no nodes selected: complete",
			nil, outside, []string{}, []string{}, []string{}, upgradeplan.WindowComplete),

		Entry("outside, concurrency 2, one applying and one new: only the applying node kept",
			utcWindow, outside, []string{"a", "z"}, []string{"a", "b"}, []string{"a"}, upgradeplan.WindowProceed),

		Entry("boundary: one second before start is outside",
			utcWindow, at(9, 59, 59), []string{}, []string{"a"}, []string{}, upgradeplan.WindowWait),
		Entry("boundary: exactly at start is inside",
			utcWindow, at(10, 0, 0), []string{}, []string{"a"}, []string{"a"}, upgradeplan.WindowProceed),
		Entry("boundary: exactly at end is inside",
			utcWindow, at(11, 0, 0), []string{}, []string{"a"}, []string{"a"}, upgradeplan.WindowProceed),
		Entry("boundary: one second after end is outside",
			utcWindow, at(11, 0, 1), []string{}, []string{"a"}, []string{}, upgradeplan.WindowWait),

		Entry("non-UTC timeZone: 03:30 UTC is 22:30 in New York, inside",
			nyWindow, at(3, 30, 0), []string{}, []string{"a"}, []string{"a"}, upgradeplan.WindowProceed),
		Entry("non-UTC timeZone: 22:30 UTC is 17:30 in New York, outside",
			nyWindow, at(22, 30, 0), []string{}, []string{"a"}, []string{}, upgradeplan.WindowWait),
		Entry("non-UTC timeZone: time given in another zone is compared as an instant",
			nyWindow, at(3, 30, 0).In(time.FixedZone("UTC+9", 9*3600)), []string{}, []string{"a"}, []string{"a"}, upgradeplan.WindowProceed),
	)

	It("matches applying nodes by hostname label, not node name", func() {
		node := &corev1.Node{ObjectMeta: metav1.ObjectMeta{
			Name:   "node-1.example.com",
			Labels: map[string]string{corev1.LabelHostname: "node-1"},
		}}
		kept, decision := upgradeplan.FilterNodesForWindow(utcWindow, false, []string{"node-1"}, []*corev1.Node{node}, outside)
		Expect(decision).To(Equal(upgradeplan.WindowProceed))
		Expect(kept).To(ConsistOf(node))
	})
})
