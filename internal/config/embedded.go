// Package config derives KubeSolo's runtime configuration.
//
// BuildEmbedded turns the resolved settings into the types.Embedded struct that
// every service is constructed from. It is deliberately free of side effects —
// no host probing, no filesystem writes, no process exit — so that the mapping
// from settings to paths can be tested directly. Host probing (node IP, MTU,
// container detection) happens in the caller and arrives here as Input.
package config

import (
	"net"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/portainer/kubesolo/internal/runtime/cri"
	"github.com/portainer/kubesolo/types"
)

// Probe carries what the host reported and BuildEmbedded cannot work out for
// itself. Everything else it needs comes from the configuration.
type Probe struct {
	// Hostname is the host's name, the fallback for kubernetes.nodeName.
	Hostname string

	NodeIP         string
	NodeIPPinned   bool
	LoadBalancerIP string
	MTU            int
	MTUPinned      bool
	ContainerMode  bool

	// RuntimeEndpoint is the endpoint parsed from runtime.endpoint. The zero
	// value means KubeSolo runs its own containerd, in which case BuildEmbedded
	// substitutes the embedded endpoint under the configured path.
	RuntimeEndpoint cri.Endpoint
}

// BindIP returns network.bindAddress when it names one address, and "" when it
// is empty or a wildcard, which both mean every interface.
func BindIP(cfg *types.Config) string {
	if ip := net.ParseIP(cfg.Network.BindAddress); ip == nil || ip.IsUnspecified() {
		return ""
	}
	return cfg.Network.BindAddress
}

// NodeIPOverride returns the node IP the configuration names: network.nodeIP,
// or a specific network.bindAddress when that is empty. Validate has made sure
// the two agree when both are set. "" means auto-detect.
func NodeIPOverride(cfg *types.Config) string {
	if cfg.Network.NodeIP != "" {
		return cfg.Network.NodeIP
	}
	return BindIP(cfg)
}

// BuildEmbedded derives every path and setting KubeSolo runs with.
func BuildEmbedded(cfg *types.Config, probe Probe) types.Embedded {
	// Container runtime endpoint. Without --container-runtime-endpoint KubeSolo
	// starts its own containerd and talks to it over the socket under --path.
	containerdSocketFile := filepath.Join(cfg.Path, types.DefaultContainerdDir, types.DefaultContainerdSocket)
	runtimeEndpoint := probe.RuntimeEndpoint
	if !runtimeEndpoint.External {
		runtimeEndpoint = cri.Embedded(containerdSocketFile)
	}

	// The node this control plane manages, defaulting to the hostname.
	//
	// Trimmed and lowercased to match what the kubelet does to --hostname-override
	// before registering. Without this a configured "Talos-CP-1" would register a
	// node called "talos-cp-1" while the NodeSetter webhook and the kubelet's
	// certificate subject kept the original spelling, and every pod would be
	// pinned to a node that does not exist. probe.Hostname is already normalised
	// by system.GetHostname.
	nodeName := strings.ToLower(strings.TrimSpace(cfg.Kubernetes.NodeName))
	if nodeName == "" {
		nodeName = probe.Hostname
	}

	// The addresses derived from the service CIDR. Validate has accepted it by
	// now, so these do not fail; were they to, the fields stay empty rather than
	// this function growing an error path for a case that cannot happen.
	kubernetesServiceIP, _ := KubernetesServiceIP(cfg.Kubernetes.ServiceCIDR)
	clusterDNS, _ := ClusterDNS(cfg)

	return types.Embedded{
		NodeName: nodeName,

		// System Node IP
		NodeIP:          probe.NodeIP,
		NodeIPSpecified: probe.NodeIPPinned,
		BindAddress:     BindIP(cfg),

		// Network MTU
		MTU:          probe.MTU,
		MTUSpecified: probe.MTUPinned,

		// Admin kubeconfig file
		AdminKubeconfigFile: filepath.Join(cfg.Path, types.DefaultPKIDir, "admin", "admin.kubeconfig"),

		// PKI paths
		PKIDir:              filepath.Join(cfg.Path, types.DefaultPKIDir),
		PKICADir:            filepath.Join(cfg.Path, types.DefaultPKIDir, "ca"),
		PKIAdminDir:         filepath.Join(cfg.Path, types.DefaultPKIDir, "admin"),
		PKIAPIServerDir:     filepath.Join(cfg.Path, types.DefaultPKIDir, "apiserver"),
		PKIControllerDir:    filepath.Join(cfg.Path, types.DefaultPKIDir, "controller-manager"),
		PKIKubeletDir:       filepath.Join(cfg.Path, types.DefaultPKIDir, "kubelet"),
		PKIWebhookDir:       filepath.Join(cfg.Path, types.DefaultPKIDir, "webhook"),
		PKIRequestHeaderDir: filepath.Join(cfg.Path, types.DefaultPKIDir, "request-header"),

		// Certificate paths
		KubeletCerts: types.KubeletCertificatePaths{
			CertificatePaths: types.CertificatePaths{
				CACert: filepath.Join(cfg.Path, types.DefaultPKIDir, "ca", "ca.crt"),
				Cert:   filepath.Join(cfg.Path, types.DefaultPKIDir, "kubelet", "kubelet.crt"),
				Key:    filepath.Join(cfg.Path, types.DefaultPKIDir, "kubelet", "kubelet.key"),
			},
		},
		APIServerCerts: types.APIServerCertificatePaths{
			CertificatePaths: types.CertificatePaths{
				CACert: filepath.Join(cfg.Path, types.DefaultPKIDir, "ca", "ca.crt"),
				Cert:   filepath.Join(cfg.Path, types.DefaultPKIDir, "apiserver", "apiserver.crt"),
				Key:    filepath.Join(cfg.Path, types.DefaultPKIDir, "apiserver", "apiserver.key"),
			},
		},
		ControllerManagerCerts: types.ControllerManagerCertificatePaths{
			CertificatePaths: types.CertificatePaths{
				CACert: filepath.Join(cfg.Path, types.DefaultPKIDir, "ca", "ca.crt"),
				Cert:   filepath.Join(cfg.Path, types.DefaultPKIDir, "controller-manager", "controller-manager.crt"),
				Key:    filepath.Join(cfg.Path, types.DefaultPKIDir, "controller-manager", "controller-manager.key"),
			},
		},
		AdminCerts: types.AdminCertificatePaths{
			CertificatePaths: types.CertificatePaths{
				CACert: filepath.Join(cfg.Path, types.DefaultPKIDir, "ca", "ca.crt"),
				Cert:   filepath.Join(cfg.Path, types.DefaultPKIDir, "admin", "admin.crt"),
				Key:    filepath.Join(cfg.Path, types.DefaultPKIDir, "admin", "admin.key"),
			},
		},
		WebhookCerts: types.WebhookCertificatePaths{
			CertificatePaths: types.CertificatePaths{
				CACert: filepath.Join(cfg.Path, types.DefaultPKIDir, "ca", "ca.crt"),
				Cert:   filepath.Join(cfg.Path, types.DefaultPKIDir, "webhook", "webhook.crt"),
				Key:    filepath.Join(cfg.Path, types.DefaultPKIDir, "webhook", "webhook.key"),
			},
		},
		CACerts: types.CACertificatePaths{
			Cert: filepath.Join(cfg.Path, types.DefaultPKIDir, "ca", "ca.crt"),
			Key:  filepath.Join(cfg.Path, types.DefaultPKIDir, "ca", "ca.key"),
		},
		RequestHeaderCerts: types.RequestHeaderCertificatePaths{
			CACert:     filepath.Join(cfg.Path, types.DefaultPKIDir, "request-header", "request-header-ca.crt"),
			CAKey:      filepath.Join(cfg.Path, types.DefaultPKIDir, "request-header", "request-header-ca.key"),
			ClientCert: filepath.Join(cfg.Path, types.DefaultPKIDir, "request-header", "request-header-client.crt"),
			ClientKey:  filepath.Join(cfg.Path, types.DefaultPKIDir, "request-header", "request-header-client.key"),
		},

		// Containerd paths
		ContainerdDir:               filepath.Join(cfg.Path, types.DefaultContainerdDir),
		ContainerdSocketFile:        containerdSocketFile,
		ContainerdBinaryFile:        filepath.Join(cfg.Path, types.DefaultContainerdDir, "containerd"),
		ContainerdImagesDir:         filepath.Join(cfg.Path, types.DefaultContainerdDir, "images"),
		ContainerdShimBinaryFile:    filepath.Join(cfg.Path, types.DefaultContainerdDir, "containerd-shim-runc-v2"),
		ContainerdConfigFile:        filepath.Join(cfg.Path, types.DefaultContainerdDir, "config.toml"),
		ContainerdRootDir:           filepath.Join(cfg.Path, types.DefaultContainerdDir, "root"),
		ContainerdStateDir:          filepath.Join(cfg.Path, types.DefaultContainerdDir, "state"),
		ContainerdRegistryConfigDir: filepath.Join(cfg.Path, types.DefaultContainerdDir, "registry"),

		// CNI paths
		ContainerdCNIDir:        filepath.Join(cfg.Path, types.DefaultContainerdDir, "cni"),
		ContainerdCNIPluginsDir: filepath.Join(cfg.Path, types.DefaultContainerdDir, "cni", "plugins"),
		ContainerdCNIConfigDir:  filepath.Join(cfg.Path, types.DefaultContainerdDir, "cni", "conf"),
		ContainerdCNIConfigFile: filepath.Join(cfg.Path, types.DefaultContainerdDir, "cni", "conf", types.DefaultCNIConfigName),

		// Crun binary
		CrunBinaryFile: filepath.Join(cfg.Path, types.DefaultContainerdDir, "crun"),

		// Container runtime
		RuntimeExternal:   runtimeEndpoint.External,
		RuntimeEndpoint:   runtimeEndpoint.URL,
		RuntimeSocketPath: runtimeEndpoint.SocketPath,

		// Kubelet paths
		KubeletDir:            filepath.Join(cfg.Path, types.DefaultKubeletDir),
		KubeletConfigDir:      filepath.Join(cfg.Path, types.DefaultKubeletDir, "config"),
		KubeletConfigFile:     filepath.Join(cfg.Path, types.DefaultKubeletDir, "config", "config.yaml"),
		KubeletDropInDir:      filepath.Join(cfg.Path, types.DefaultKubeletDir, "config.d"),
		KubeletKubeConfigFile: filepath.Join(cfg.Path, types.DefaultPKIDir, "kubelet", "kubelet.kubeconfig"),
		KubeletPluginsDir:     filepath.Join(cfg.Path, types.DefaultKubeletDir, "volumeplugins"),

		// API Server paths
		APIServerDir:          filepath.Join(cfg.Path, types.DefaultAPIServerDir),
		ServiceAccountKeyFile: filepath.Join(cfg.Path, types.DefaultPKIDir, "apiserver", "service-account.key"),
		// API Server extra SANs
		APIServerExtraSANs:                cfg.Kubernetes.APIServer.ExtraSANs,
		APIServerAuthenticationConfigFile: cfg.Kubernetes.APIServer.AuthenticationConfigFile,

		// Kine paths
		KineDir:        filepath.Join(cfg.Path, types.KubesoloKineDir),
		KineSocketFile: filepath.Join(cfg.Path, types.KubesoloKineDir, "socket"),

		// Controller manager paths
		ControllerDir: filepath.Join(cfg.Path, types.KubesoloControllerManagerDir),

		// Webhook paths
		WebhookDir: filepath.Join(cfg.Path, types.KubesoloWebhookDir),

		// Image paths
		PortainerEdgeImageFile:        filepath.Join(cfg.Path, types.DefaultContainerdDir, "images", "portainer-agent.tar.gz"),
		CorednsImageFile:              filepath.Join(cfg.Path, types.DefaultContainerdDir, "images", "coredns.tar.gz"),
		SandboxImageFile:              filepath.Join(cfg.Path, types.DefaultContainerdDir, "images", "pause.tar.gz"),
		LocalPathProvisionerImageFile: filepath.Join(cfg.Path, types.DefaultContainerdDir, "images", "local-path-provisioner.tar.gz"),

		// Load Balancer
		LoadBalancer:   cfg.Network.LoadBalancer.Enabled,
		LoadBalancerIP: probe.LoadBalancerIP,

		// Ports
		APIServerPort:         cfg.Kubernetes.APIServer.Port,
		ControllerManagerPort: cfg.Kubernetes.ControllerManager.Port,
		KubeletPort:           cfg.Kubernetes.Kubelet.Port,
		KubeletHealthzPort:    cfg.Kubernetes.Kubelet.HealthzPort,
		KubeProxyHealthzPort:  cfg.Kubernetes.KubeProxy.HealthzPort,
		WebhookPort:           cfg.Kubernetes.Webhook.Port,
		KinePort:              cfg.Storage.Kine.Port,
		KineEndpoint:          net.JoinHostPort("127.0.0.1", strconv.Itoa(cfg.Storage.Kine.Port)),
		PprofPort:             cfg.Logging.PprofPort,
		D2KPort:               cfg.D2K.Port,

		// Cluster networks
		PodCIDR:             cfg.Kubernetes.PodCIDR,
		ServiceCIDR:         cfg.Kubernetes.ServiceCIDR,
		KubernetesServiceIP: kubernetesServiceIP,
		ClusterDNS:          clusterDNS,
		DNSStubZones:        cfg.Kubernetes.DNSStubZones,

		// Local Path Storage
		LocalPathStorageDir: filepath.Join(cfg.Path, types.DefaultLocalPathStorageDir),
		LocalStorage:        cfg.Storage.LocalPath.Enabled,

		// Portainer Edge
		IsPortainerEdge:    cfg.Portainer.EdgeID != "" && cfg.Portainer.EdgeKey != "",
		PortainerEdgeImage: cfg.Portainer.Image,

		// Container Mode
		ContainerMode: probe.ContainerMode,

		// IPv6
		DisableIPv6: cfg.Network.DisableIPv6,

		// d2k integration
		D2K:          cfg.D2K.Enabled,
		D2KNamespace: cfg.D2K.Namespace,
		D2KCerts: types.D2KCertificatePaths{
			CACert:     filepath.Join(cfg.Path, types.DefaultPKIDir, "ca", "ca.crt"),
			ServerCert: filepath.Join(cfg.Path, types.DefaultPKIDir, types.DefaultD2KDir, "server.crt"),
			ServerKey:  filepath.Join(cfg.Path, types.DefaultPKIDir, types.DefaultD2KDir, "server.key"),
			ClientCert: filepath.Join(cfg.Path, types.DefaultPKIDir, types.DefaultD2KDir, "client.crt"),
			ClientKey:  filepath.Join(cfg.Path, types.DefaultPKIDir, types.DefaultD2KDir, "client.key"),
		},
		D2KImageFile: filepath.Join(cfg.Path, types.DefaultContainerdDir, "images", "d2k.tar.gz"),

		// CPU manager
		CPUManager:     cfg.Kubernetes.Kubelet.CPUManager,
		SystemReserved: cfg.Kubernetes.Kubelet.SystemReserved,

		// Metrics endpoint
		Metrics: cfg.Metrics,
	}
}
