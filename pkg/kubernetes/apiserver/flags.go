package apiserver

import (
	"strconv"

	"github.com/portainer/kubesolo/internal/logging"
	"github.com/spf13/cobra"
)

func (s *service) configureAPIServerFlags(command *cobra.Command) error {
	flags := command.Flags()

	// networking settings
	_ = flags.Set("insecure-port", "0")
	_ = flags.Set("advertise-address", s.nodeIP)
	_ = flags.Set("secure-port", strconv.Itoa(s.port))
	if s.bindAddress != "" {
		_ = flags.Set("bind-address", s.bindAddress)
	}
	_ = flags.Set("service-cluster-ip-range", s.serviceCIDR)

	// etcd configuration
	_ = flags.Set("etcd-servers", s.kineEndpoint)

	// security and certificates
	_ = flags.Set("cert-dir", s.pkiAPIServerDir)
	_ = flags.Set("client-ca-file", s.caFile)
	_ = flags.Set("kubelet-client-certificate", s.apiServerCertFile)
	_ = flags.Set("kubelet-client-key", s.apiServerKeyFile)
	_ = flags.Set("kubelet-preferred-address-types", "InternalIP,ExternalIP,Hostname")
	_ = flags.Set("service-account-issuer", "kubernetes.default.svc")
	_ = flags.Set("service-account-signing-key-file", s.serviceAccountKeyFile)
	_ = flags.Set("service-account-key-file", s.serviceAccountKeyFile)
	_ = flags.Set("api-audiences", "kubernetes.default.svc")
	_ = flags.Set("authentication-config", s.authenticationConfigFile)

	// request header authentication (aggregation layer)
	_ = flags.Set("requestheader-client-ca-file", s.requestHeaderCAFile)
	_ = flags.Set("requestheader-allowed-names", "system:auth-proxy")
	_ = flags.Set("requestheader-extra-headers-prefix", "X-Remote-Extra-")
	_ = flags.Set("requestheader-group-headers", "X-Remote-Group")
	_ = flags.Set("requestheader-username-headers", "X-Remote-User")
	_ = flags.Set("proxy-client-cert-file", s.requestHeaderClientCert)
	_ = flags.Set("proxy-client-key-file", s.requestHeaderClientKey)

	// authorization
	_ = flags.Set("allow-privileged", "true")
	_ = flags.Set("authorization-mode", "Node,RBAC")

	// feature gates - disable SizeBasedListCostEstimate to suppress "Error getting keys" messages
	_ = flags.Set("feature-gates", "SizeBasedListCostEstimate=false")

	// shutdown - close the listener once in-flight requests drain instead of
	// waiting up to --request-timeout (60s) for open watches to go away
	_ = flags.Set("shutdown-send-retry-after", "true")

	// logging - write through the kubesolo logger
	_ = flags.Set("logging-format", logging.K8sLogFormat)

	return nil
}
