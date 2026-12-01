package plan

import (
	"fmt"
	"net/url"
	"slices"
	"strings"

	upgradeapiv1 "github.com/rancher/system-upgrade-controller/pkg/apis/upgrade.cattle.io/v1"
	"k8s.io/apimachinery/pkg/util/validation"
)

const (
	// AnnotationPause on a Plan, with any value but "false", stops it from starting nodes. A node
	// that is already being upgraded finishes.
	AnnotationPause = "glueops.upgrade.cattle.io/pause"
	// AnnotationAbandonRound, set on a Plan to the version it is rolling out, gives up the rest
	// of that round: no further node is started for it, and the next version from the channel
	// is adopted without waiting for it to complete. Naming the version makes it apply once,
	// to that round only.
	AnnotationAbandonRound = "glueops.upgrade.cattle.io/abandon-round"
)

func abandonsRound(plan *upgradeapiv1.Plan) bool {
	return plan.Status.LatestVersion != "" && plan.Annotations[AnnotationAbandonRound] == plan.Status.LatestVersion
}

// StopReason says why the Plan may not start nodes, as a reason for its Complete condition: "Paused",
// "Abandoned", or "" when it may. A round is only abandoned once nothing more is started for it:
// otherwise the next node would start before the channel is asked for a newer version.
func StopReason(plan *upgradeapiv1.Plan) string {
	pause, paused := plan.Annotations[AnnotationPause]
	switch {
	case paused && pause != "false":
		// a mistyped value must not let a Plan run that someone meant to stop
		return "Paused"
	case abandonsRound(plan):
		return "Abandoned"
	}
	return ""
}

// AdoptChannelVersion reports whether a version resolved from the Plan's channel may replace the
// one the Plan has. A round stays on one version: once a node has started on it, a new one waits
// until every node is done, however long that takes and whatever happened to a node, unless a
// person abandons the round. nodesDone counts the nodes that carry the Plan's current hash and
// jobs the Jobs that exist for it, failed or not: a first node that failed has started the round
// too. A version set by hand in the spec is not subject to this.
func AdoptChannelVersion(plan *upgradeapiv1.Plan, latest string, roundComplete bool, nodesDone, jobs int) bool {
	roundStarted := len(plan.Status.Applying) > 0 || nodesDone > 0 || jobs > 0
	return plan.Status.LatestVersion == "" || plan.Status.LatestVersion == latest || roundComplete || !roundStarted || abandonsRound(plan)
}

// CheckChannelVersion refuses what a channel can answer that is not a version. Upstream takes the
// last part of a redirect's path, and of the channel URL itself for any other answer below 400.
// So a "latest release" link gives "releases" for a repository without releases and "latest"
// for one that was renamed: every Plan would run a round for that word and then never see a
// release again. The version also becomes a label on Jobs, which must be able to hold it.
func CheckChannelVersion(channel, version string) error {
	if problems := validation.IsValidLabelValue(version); version == "" || len(problems) > 0 {
		return fmt.Errorf("%.80q cannot be a label value", version)
	}
	if parsed, err := url.Parse(channel); err == nil && slices.Contains(strings.Split(parsed.Path, "/"), version) {
		return fmt.Errorf("%q is part of the channel URL, not a version", version)
	}
	return nil
}
