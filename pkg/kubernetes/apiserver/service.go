package apiserver

import (
	"context"
	"sync"

	"github.com/portainer/kubesolo/pkg/kubernetes/webhook"
	"github.com/portainer/kubesolo/types"
)

// service is the service for the API server
type service struct {
	wg                       sync.WaitGroup
	apiServerReady           chan struct{}
	ctx                      context.Context
	cancel                   context.CancelFunc
	serverPath               string
	nodeName                 string
	nodeIP                   string
	bindAddress              string
	pkiAPIServerDir          string
	caFile                   string
	apiServerCertFile        string
	apiServerKeyFile         string
	adminCertFile            string
	adminKeyFile             string
	adminKubeconfig          string
	containerMode            bool
	serviceAccountKeyFile    string
	authenticationConfigFile string
	requestHeaderCAFile      string
	requestHeaderClientCert  string
	requestHeaderClientKey   string
	port                     int
	serviceCIDR              string
	kineEndpoint             string
	kubeSoloWebhook          *webhook.Service
}

// NewService creates a new API server service
func NewService(ctx context.Context, cancel context.CancelFunc, apiServerReady chan struct{}, nodeName string, embedded types.Embedded) *service {
	return &service{
		apiServerReady:           apiServerReady,
		ctx:                      ctx,
		cancel:                   cancel,
		serverPath:               embedded.APIServerDir,
		nodeName:                 nodeName,
		nodeIP:                   embedded.NodeIP,
		bindAddress:              embedded.BindAddress,
		pkiAPIServerDir:          embedded.PKIAPIServerDir,
		caFile:                   embedded.CACerts.Cert,
		apiServerCertFile:        embedded.APIServerCerts.Cert,
		apiServerKeyFile:         embedded.APIServerCerts.Key,
		adminCertFile:            embedded.AdminCerts.Cert,
		adminKeyFile:             embedded.AdminCerts.Key,
		adminKubeconfig:          embedded.AdminKubeconfigFile,
		containerMode:            embedded.ContainerMode,
		serviceAccountKeyFile:    embedded.ServiceAccountKeyFile,
		authenticationConfigFile: embedded.APIServerAuthenticationConfigFile,
		requestHeaderCAFile:      embedded.RequestHeaderCerts.CACert,
		requestHeaderClientCert:  embedded.RequestHeaderCerts.ClientCert,
		requestHeaderClientKey:   embedded.RequestHeaderCerts.ClientKey,
		port:                     embedded.APIServerPort,
		serviceCIDR:              embedded.ServiceCIDR,
		kineEndpoint:             embedded.KineEndpoint,
		kubeSoloWebhook:          webhook.NewService(nodeName, embedded.LoadBalancerIP, embedded.PKIDir, embedded.AdminKubeconfigFile, embedded.LoadBalancer, embedded.WebhookPort),
	}
}
