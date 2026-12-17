package controller

import (
	"testing"

	"k8s.io/kubernetes/cmd/kube-controller-manager/app"
)

// The controller manager's /healthz answers without authentication and only
// KubeSolo's own health check calls it, so its secure port must not listen on
// every interface.
func TestSecurePortBindsToLoopback(t *testing.T) {
	command := app.NewControllerManagerCommand()
	(&service{port: 10257}).configureControllerManagerFlags(command)

	const name = "bind-address"

	flag := command.Flags().Lookup(name)
	if flag == nil {
		t.Fatalf("%s: flag not found on the kube-controller-manager command", name)
	}

	if got, want := flag.Value.String(), "127.0.0.1"; got != want {
		t.Errorf("%s = %q, want %q", name, got, want)
	}
}
