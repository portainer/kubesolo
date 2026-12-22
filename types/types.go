package types

// CertificatePaths defines the paths for a specific certificate type
type CertificatePaths struct {
	CACert string
	Cert   string
	Key    string
}

// CACertificatePaths defines paths for CA certificates
type CACertificatePaths struct {
	Cert string
	Key  string
}

// KubeletCertificatePaths defines paths for kubelet certificates
type KubeletCertificatePaths struct {
	CertificatePaths
}

// APIServerCertificatePaths defines paths for API server certificates
type APIServerCertificatePaths struct {
	CertificatePaths
}

// ControllerManagerCertificatePaths defines paths for controller manager certificates
type ControllerManagerCertificatePaths struct {
	CertificatePaths
}

// AdminCertificatePaths defines paths for admin certificates
type AdminCertificatePaths struct {
	CertificatePaths
}

// WebhookCertificatePaths defines paths for webhook certificates
type WebhookCertificatePaths struct {
	CertificatePaths
}

// RequestHeaderCertificatePaths defines paths for request header CA and client certificates
type RequestHeaderCertificatePaths struct {
	CACert     string
	CAKey      string
	ClientCert string
	ClientKey  string
}

// D2KCertificatePaths defines paths for the d2k TLS material.
// CACert is the kubesolo CA certificate that signs both server and client certs;
// it is the existing /var/lib/kubesolo/pki/ca/ca.crt and is referenced by docker
// CLI clients via --tlscacert. ServerCert/ServerKey are mounted into the d2k pod
// as /etc/d2k/tls/tls.crt and tls.key. ClientCert/ClientKey are used by docker
// CLI clients via --tlscert and --tlskey.
type D2KCertificatePaths struct {
	CACert     string
	ServerCert string
	ServerKey  string
	ClientCert string
	ClientKey  string
}

type Embedded struct {
	// NodeName is the name of the single node this control plane manages. It is
	// the kubelet's registered node name, the subject of its client certificate
	// and its RBAC binding, and the node the NodeSetter webhook pins pods to.
	// Resolved from kubernetes.nodeName, falling back to the hostname.
	NodeName string

	// System Node IP
	NodeIP string

	// NodeIPSpecified is true when the node IP was explicitly set via --node-ip
	// (rather than auto-detected). When set, the API server cert SANs are scoped
	// to this IP instead of every local interface address.
	NodeIPSpecified bool

	// BindAddress is the address the API server and the kubelet listen on, and
	// that KubeSolo reaches them at for health checks. Empty means every
	// interface, reached on loopback.
	BindAddress string

	// Network MTU used by the embedded CNI bridge (cni0) and pod veth interfaces
	MTU int

	// MTUSpecified is true when the MTU was explicitly set via --mtu (rather
	// than auto-detected).
	MTUSpecified bool

	// PKI directories
	PKIDir              string
	PKICADir            string
	PKIAdminDir         string
	PKIAPIServerDir     string
	PKIControllerDir    string
	PKIKubeletDir       string
	PKIWebhookDir       string
	PKIRequestHeaderDir string

	// Admin kubeconfig file
	AdminKubeconfigFile string

	// Certificate paths
	KubeletCerts           KubeletCertificatePaths
	APIServerCerts         APIServerCertificatePaths
	ControllerManagerCerts ControllerManagerCertificatePaths
	AdminCerts             AdminCertificatePaths
	WebhookCerts           WebhookCertificatePaths
	CACerts                CACertificatePaths
	RequestHeaderCerts     RequestHeaderCertificatePaths

	// Containerd directories and files
	ContainerdDir               string
	ContainerdSocketFile        string
	ContainerdBinaryFile        string
	ContainerdImagesDir         string
	ContainerdConfigFile        string
	ContainerdShimBinaryFile    string
	ContainerdRootDir           string
	ContainerdStateDir          string
	ContainerdRegistryConfigDir string

	// Conitainerd CNI directories and files
	ContainerdCNIDir        string
	ContainerdCNIPluginsDir string
	ContainerdCNIConfigDir  string
	ContainerdCNIConfigFile string

	// Crun binary
	CrunBinaryFile string

	// Container runtime. RuntimeExternal is true when KubeSolo attaches to a
	// host-managed CRI runtime given with --container-runtime-endpoint instead of
	// starting its own embedded containerd. RuntimeEndpoint is populated in both
	// cases — for the embedded containerd it is "unix://" + ContainerdSocketFile —
	// so consumers need only one code path. RuntimeSocketPath is the filesystem
	// path of RuntimeEndpoint.
	// RuntimeCgroupDriver is the cgroup driver reported by an external runtime over
	// CRI, which the kubelet must match. Empty when the runtime does not report one,
	// in which case the kubelet detects the driver from the host instead.
	RuntimeExternal     bool
	RuntimeEndpoint     string
	RuntimeSocketPath   string
	RuntimeCgroupDriver string

	// Kubelet directories
	KubeletDir            string
	KubeletConfigDir      string
	KubeletConfigFile     string
	KubeletDropInDir      string
	KubeletKubeConfigFile string
	KubeletPluginsDir     string

	// API Server directory
	APIServerDir          string
	ServiceAccountKeyFile string
	// API Server extra SANs
	APIServerExtraSANs []string
	// API Server structured authentication configuration file
	APIServerAuthenticationConfigFile string

	// Kine directories and files
	KineDir        string
	KineSocketFile string

	// Controller manager directory
	ControllerDir string

	// Webhook directory
	WebhookDir string

	// Images
	PortainerEdgeImageFile        string
	CorednsImageFile              string
	SandboxImageFile              string
	LocalPathProvisionerImageFile string
	D2KImageFile                  string

	// Load Balancer
	LoadBalancer bool

	// LoadBalancerIP is the IP published as the LoadBalancer EXTERNAL-IP.
	// Defaults to NodeIP unless overridden with --load-balancer-ip.
	LoadBalancerIP string

	// Ports the control plane listens on (kubernetes.*.port, storage.kine.port,
	// logging.pprofPort, d2k.port). KineEndpoint is kine's address on loopback.
	APIServerPort         int
	ControllerManagerPort int
	KubeletPort           int
	KubeletHealthzPort    int
	KubeProxyHealthzPort  int
	WebhookPort           int
	KinePort              int
	KineEndpoint          string
	PprofPort             int
	D2KPort               int

	// Cluster networks (kubernetes.podCIDR, kubernetes.serviceCIDR,
	// kubernetes.clusterDNS). KubernetesServiceIP is the first address of
	// ServiceCIDR; ClusterDNS is the CoreDNS Service's cluster IP, resolved.
	PodCIDR             string
	ServiceCIDR         string
	KubernetesServiceIP string
	ClusterDNS          string

	// DNSStubZones are the zones CoreDNS forwards to their own servers
	// (kubernetes.dnsStubZones).
	DNSStubZones map[string]string

	// Local Path Storage
	LocalPathStorageDir string
	LocalStorage        bool

	// Portainer Edge
	IsPortainerEdge    bool
	PortainerEdgeImage string

	// Container Mode
	ContainerMode bool

	// IPv6
	DisableIPv6 bool

	// d2k integration
	D2K          bool
	D2KNamespace string
	D2KCerts     D2KCertificatePaths

	// Metrics endpoint configuration
	Metrics MetricsConfig

	// CPU manager configuration
	CPUManager CPUManagerConfig

	// SystemReserved is the resource list withheld from node allocatable for the
	// host, e.g. {"cpu": "1", "memory": "500Mi"}
	SystemReserved map[string]string
}

// CPUManagerConfig contains the kubelet CPU manager settings. With Policy set to
// CPUManagerPolicyStatic, Guaranteed-QoS pods requesting whole CPUs are given
// exclusive cores. ReservedCPUs is the cpuset held back for the system and
// kubesolo itself, which the static policy requires to be non-empty.
type CPUManagerConfig struct {
	Policy        string            `json:"policy"`
	PolicyOptions map[string]string `json:"policyOptions,omitempty"`
	ReservedCPUs  string            `json:"reservedCPUs"`
}

// MetricsConfig contains configuration for the kubesolo Prometheus metrics endpoint.
// When Enabled is true, kubesolo serves a /metrics HTTP endpoint exposing
// control plane health gauges, kine DB size, and build info.
type MetricsConfig struct {
	Enabled     bool   `json:"enabled"`
	BindAddress string `json:"bindAddress"`
}

// EdgeAgentConfig contains configuration for Portainer Edge Agent
type EdgeAgentConfig struct {
	Image            string
	EdgeID           string
	EdgeKey          string
	EdgeAsync        bool
	EdgeInsecurePoll string
	EdgeSecret       string
	EnvVars          map[string]string

	// APISocketDir is a host directory holding a KubeSolo API socket for the
	// agent, mounted into its pod. Empty means the agent gets no access to the
	// API.
	APISocketDir string
}
