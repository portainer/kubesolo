package apiserver

import (
	"crypto/tls"
	"fmt"
	"net/http"
	"time"

	"github.com/portainer/kubesolo/internal/runtime/network"
)

// checkAPIServerReadiness checks if the API server is ready to serve requests
// by verifying /healthz, /readyz, and /livez endpoints
func (s *service) checkAPIServerReadiness() error {
	client := &http.Client{
		Timeout: 5 * time.Second,
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{
				InsecureSkipVerify: true,
			},
		},
	}

	endpoints := []string{"/healthz", "/readyz", "/livez"}
	for _, endpoint := range endpoints {
		req, err := http.NewRequestWithContext(s.ctx, http.MethodGet, network.LocalURL("https", s.bindAddress, s.port, endpoint), nil)
		if err != nil {
			return fmt.Errorf("failed to create %s check request: %v", endpoint, err)
		}

		if err := network.IsComponentHealthy(client, req, "apiserver"); err != nil {
			return fmt.Errorf("apiserver %s check failed: %v", endpoint, err)
		}
	}

	return nil
}
