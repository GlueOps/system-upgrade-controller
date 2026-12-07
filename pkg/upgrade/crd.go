package upgrade

// GlueOps fork: SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS=false leaves the Plan CRD to another installer.
//
// Upstream creates or replaces the CRD at every start with a full update, which drops every label and
// annotation another installer set on it and takes its fields over. Where the CRD is installed by
// something else (GlueOps' platform-crds bundle, applied with server-side apply), the controller only
// waits for it to be there and established, and fails to start if it is not.

import (
	"context"
	"fmt"
	"time"

	"github.com/rancher/system-upgrade-controller/pkg/crds"
	upgradeplan "github.com/rancher/system-upgrade-controller/pkg/upgrade/plan"
	"github.com/sirupsen/logrus"
	"k8s.io/apiextensions-apiserver/pkg/client/clientset/clientset"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/wait"
)

// setUpCRD registers the embedded CRDs, as upstream does, unless SkipCRDs is set; then it only waits for them.
func (ctl *Controller) setUpCRD(ctx context.Context) error {
	if !ctl.SkipCRDs {
		return ctl.registerCRD(ctx)
	}
	return ctl.waitForCRD(ctx)
}

// waitForCRD waits up to readyDuration for every embedded CRD to exist and be established, without writing to it.
func (ctl *Controller) waitForCRD(ctx context.Context) error {
	want, err := crds.List()
	if err != nil {
		return err
	}
	client, err := clientset.NewForConfig(ctl.cfg)
	if err != nil {
		return err
	}
	for _, c := range want {
		logrus.Infof("Waiting for CRD %s, installed by another installer (SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS=false)", c.Name)
		var last error
		err := wait.PollUntilContextTimeout(ctx, 2*time.Second, readyDuration, true, func(ctx context.Context) (bool, error) {
			live, err := client.ApiextensionsV1().CustomResourceDefinitions().Get(ctx, c.Name, metav1.GetOptions{})
			if err != nil {
				if ctx.Err() == nil { // keep the last real answer, not the poll's own timeout
					last = err
				}
				return false, nil
			}
			if !upgradeplan.CRDEstablished(live) {
				last = fmt.Errorf("not established")
				return false, nil
			}
			return true, nil
		})
		if err != nil {
			return fmt.Errorf("CRD %s is not installed and established (%v): with SYSTEM_UPGRADE_CONTROLLER_MANAGE_CRDS=false it must be installed before the controller starts", c.Name, last)
		}
	}
	return nil
}
