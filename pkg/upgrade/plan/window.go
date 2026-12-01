package plan

import (
	"slices"
	"time"

	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	upgradenode "github.com/rancher/system-upgrade-controller/pkg/upgrade/node"
	corev1 "k8s.io/api/core/v1"
)

// WindowDecision is what the Plan should do with the nodes left by FilterNodesForWindow.
type WindowDecision int

const (
	// WindowProceed means jobs should be synced for the returned nodes.
	WindowProceed WindowDecision = iota
	// WindowWait means nodes were selected, but none of them may start outside the window.
	WindowWait
	// WindowComplete means no nodes were selected at all.
	WindowComplete
)

// FilterNodesForWindow applies the Plan's time window as a per-node start gate.
// Inside the window, or when no window is set, every selected node is kept.
// Outside it, or when the Plan is paused, only nodes whose hostname is already in applying are kept, so that
// in-progress nodes can finish (or retry) but no new node is started.
func FilterNodesForWindow(window *upgradeapiv1.TimeWindowSpec, paused bool, applying []string, selected []*corev1.Node, now time.Time) ([]*corev1.Node, WindowDecision) {
	if len(selected) == 0 {
		return nil, WindowComplete
	}
	if !paused && (window == nil || window.Contains(now)) {
		return selected, WindowProceed
	}
	var kept []*corev1.Node
	for _, node := range selected {
		if slices.Contains(applying, upgradenode.Hostname(node)) {
			kept = append(kept, node)
		}
	}
	if len(kept) == 0 {
		return nil, WindowWait
	}
	return kept, WindowProceed
}
