package plan

import (
	apiextv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
)

// CRDEstablished tells whether the API server serves a CRD: its Established condition is True.
// With SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS=false the controller starts only once this holds for the Plan CRD.
func CRDEstablished(crd *apiextv1.CustomResourceDefinition) bool {
	if crd == nil {
		return false
	}
	for _, cond := range crd.Status.Conditions {
		if cond.Type == apiextv1.Established && cond.Status == apiextv1.ConditionTrue {
			return true
		}
	}
	return false
}
