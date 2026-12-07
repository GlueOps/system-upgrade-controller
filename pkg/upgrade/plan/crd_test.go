package plan_test

import (
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	upgradeplan "github.com/rancher/system-upgrade-controller/pkg/upgrade/plan"
	apiextv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
)

var _ = Describe("CRDEstablished", func() {
	with := func(conds ...apiextv1.CustomResourceDefinitionCondition) *apiextv1.CustomResourceDefinition {
		return &apiextv1.CustomResourceDefinition{Status: apiextv1.CustomResourceDefinitionStatus{Conditions: conds}}
	}
	cond := func(t apiextv1.CustomResourceDefinitionConditionType, s apiextv1.ConditionStatus) apiextv1.CustomResourceDefinitionCondition {
		return apiextv1.CustomResourceDefinitionCondition{Type: t, Status: s}
	}

	DescribeTable("is true only for Established=True",
		func(crd *apiextv1.CustomResourceDefinition, want bool) {
			Expect(upgradeplan.CRDEstablished(crd)).To(Equal(want))
		},
		Entry("no CRD", nil, false),
		Entry("no conditions yet", with(), false),
		Entry("names accepted but not established", with(cond(apiextv1.NamesAccepted, apiextv1.ConditionTrue)), false),
		Entry("established false", with(cond(apiextv1.Established, apiextv1.ConditionFalse)), false),
		Entry("established unknown", with(cond(apiextv1.Established, apiextv1.ConditionUnknown)), false),
		Entry("established", with(cond(apiextv1.NamesAccepted, apiextv1.ConditionTrue), cond(apiextv1.Established, apiextv1.ConditionTrue)), true),
		Entry("terminating but still established", with(cond(apiextv1.Terminating, apiextv1.ConditionTrue), cond(apiextv1.Established, apiextv1.ConditionTrue)), true),
	)
})
