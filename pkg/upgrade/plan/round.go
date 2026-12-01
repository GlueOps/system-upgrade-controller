package plan

import (
	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
)

const (
	// AnnotationPause, set to "true" on a Plan, stops it from starting nodes. A node that is
	// already being upgraded finishes.
	AnnotationPause = "glueops.upgrade.cattle.io/pause"
	// AnnotationAbandonRound, set on a Plan to the version it is rolling out, gives up the rest
	// of that round: no further node is started for it, and the next version from the channel
	// is adopted without waiting for it to complete. Naming the version makes it apply once,
	// to that round only.
	AnnotationAbandonRound = "glueops.upgrade.cattle.io/abandon-round"
)

// Paused reports whether the Plan is marked as paused.
func Paused(plan *upgradeapiv1.Plan) bool {
	return plan.Annotations[AnnotationPause] == "true"
}

// AbandonsRound reports whether the Plan is marked to give up the round for its current version.
func AbandonsRound(plan *upgradeapiv1.Plan) bool {
	return plan.Status.LatestVersion != "" && plan.Annotations[AnnotationAbandonRound] == plan.Status.LatestVersion
}

// Stopped says why the Plan may not start nodes, as a reason for its Complete condition: "Paused",
// "Abandoned", or "" when it may. A round is only abandoned once nothing more is started for it:
// otherwise the next node would start before the channel is asked for a newer version.
func Stopped(plan *upgradeapiv1.Plan) string {
	switch {
	case Paused(plan):
		return "Paused"
	case AbandonsRound(plan):
		return "Abandoned"
	}
	return ""
}

// AdoptChannelVersion reports whether a version resolved from the Plan's channel may replace the
// one the Plan has. A round stays on one version: a new one waits until every node is done with
// the current one, however long that takes and whatever happened to a node, unless a person
// abandons the round. A version set by hand in the spec is not subject to this.
func AdoptChannelVersion(plan *upgradeapiv1.Plan, latest string, roundComplete bool) bool {
	return plan.Status.LatestVersion == "" || plan.Status.LatestVersion == latest || roundComplete || AbandonsRound(plan)
}
