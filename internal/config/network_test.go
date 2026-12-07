package config

import (
	"testing"

	"github.com/portainer/kubesolo/types"
)

// TestHostPortsFollowKubeProxy pins that a disabled kube-proxy does not reserve
// its health port. HostPorts is what the installer and kubesoloctl check fail a
// port conflict on, and what validatePorts refuses a duplicate from, so a port
// nothing binds must not be listed in it.
func TestHostPortsFollowKubeProxy(t *testing.T) {
	holds := func(ports []PortUse, port int) bool {
		for _, p := range ports {
			if p.Port == port {
				return true
			}
		}
		return false
	}

	enabled := HostPorts(Defaults())
	if !holds(enabled, types.DefaultKubeProxyHealthzPort) {
		t.Errorf("HostPorts omits kube-proxy's health port %d while kube-proxy is enabled", types.DefaultKubeProxyHealthzPort)
	}

	cfg := Defaults()
	cfg.Kubernetes.KubeProxy.Enabled = false
	disabled := HostPorts(cfg)

	if holds(disabled, types.DefaultKubeProxyHealthzPort) {
		t.Errorf("HostPorts still reserves kube-proxy's health port %d while kube-proxy is disabled", types.DefaultKubeProxyHealthzPort)
	}
	if want := len(enabled) - 1; len(disabled) != want {
		t.Errorf("HostPorts returned %d ports with kube-proxy disabled, want %d: only the kube-proxy port may drop out", len(disabled), want)
	}
}

// TestKubeProxyHealthzPortMayCollideWhenDisabled covers the other side of the
// same accounting: a port only kube-proxy would have bound is nobody's, so a
// configuration that gives it away must not be refused as a duplicate.
func TestKubeProxyHealthzPortMayCollideWhenDisabled(t *testing.T) {
	cfg := Defaults()
	cfg.Kubernetes.KubeProxy.HealthzPort = cfg.Kubernetes.Kubelet.HealthzPort

	if _, err := Validate(cfg, testHost()); err == nil {
		t.Error("with kube-proxy enabled, two components on one port must be refused")
	}

	cfg.Kubernetes.KubeProxy.Enabled = false
	if _, err := Validate(cfg, testHost()); err != nil {
		t.Errorf("with kube-proxy disabled, its port is free and the collision is not one: %v", err)
	}
}
