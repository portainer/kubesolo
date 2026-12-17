package kubeproxy

import (
	"net"
	"strconv"

	"github.com/portainer/kubesolo/internal/logging"
	"github.com/portainer/kubesolo/internal/runtime/network"
	"github.com/rs/zerolog/log"
	"github.com/spf13/cobra"
)

// detectProxyMode returns "iptables" when the masquerade rule is programmed
// through iptables, otherwise "nftables", so kube-proxy and the masquerade rule
// always agree. kube-proxy nftables mode is stable since Kubernetes 1.31.
func detectProxyMode() string {
	if !network.UseIPTables() {
		log.Info().Str("component", "kubeproxy").Msg("iptables not usable on this host, using nftables proxy mode")
		return "nftables"
	}
	return "iptables"
}

func (s *service) configureKubeProxyFlags(command *cobra.Command) {
	flags := command.Flags()

	proxyMode := detectProxyMode()

	// networking settings
	_ = flags.Set("kubeconfig", s.adminKubeconfigFile)
	_ = flags.Set("hostname-override", s.nodeName)
	_ = flags.Set("cluster-cidr", s.podCIDR)
	// Loopback only: KubeSolo's own health check is the only caller, and the
	// endpoint needs no authentication.
	_ = flags.Set("healthz-bind-address", net.JoinHostPort("127.0.0.1", strconv.Itoa(s.healthzPort)))
	_ = flags.Set("metrics-bind-address", "")

	// performance settings
	_ = flags.Set("oom-score-adj", "-998")

	// proxy mode and conntrack settings
	_ = flags.Set("proxy-mode", proxyMode)
	if s.containerMode {
		// In container mode, avoid writing to /proc/sys/net/netfilter which may be
		// read-only depending on the container runtime. Zero leaves the kernel
		// value alone. The timeouts matter as much as the maximums: kube-proxy
		// exits outright when it cannot write them. The UDP timeouts already
		// default to zero, so only these four are set.
		_ = flags.Set("conntrack-max-per-core", "0")
		_ = flags.Set("conntrack-min", "0")
		_ = flags.Set("conntrack-tcp-timeout-established", "0s")
		_ = flags.Set("conntrack-tcp-timeout-close-wait", "0s")
	}

	if proxyMode == "iptables" {
		_ = flags.Set("masquerade-all", "true")
	}

	// logging - write through the kubesolo logger
	_ = flags.Set("logging-format", logging.K8sLogFormat)
}
