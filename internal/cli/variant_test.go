package cli

import (
	"encoding/json"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/portainer/kubesolo/internal/cli/ui"
	"github.com/portainer/kubesolo/internal/upgrade"
	"github.com/portainer/kubesolo/pkg/components/configapi"
)

// statusAPI serves st on /api/v1/status over a unix socket and returns a
// client for it.
func statusAPI(t *testing.T, st upgrade.Status) *configapi.Client {
	t.Helper()
	dir, err := os.MkdirTemp("", "ks")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	socket := filepath.Join(dir, "api.sock")
	ln, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/status" {
			http.NotFound(w, r)
			return
		}
		_ = json.NewEncoder(w).Encode(st)
	})}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	return configapi.NewClient(socket)
}

// fakeBinary writes a kubesolo that prints out for --version.
func fakeBinary(t *testing.T, out string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "kubesolo")
	if err := os.WriteFile(path, []byte("#!/bin/sh\necho '"+out+"'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return path
}

// offlineDataDir is a data directory the offline build has started from.
func offlineDataDir(t *testing.T) string {
	t.Helper()
	dataDir := t.TempDir()
	images := filepath.Join(dataDir, "containerd", "images")
	if err := os.MkdirAll(images, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(images, "local-path-provisioner.tar.gz"), []byte("image"), 0o644); err != nil {
		t.Fatal(err)
	}
	return dataDir
}

func TestUpgradeVariant(t *testing.T) {
	const oldLine = `{"level":"info","version":"v1.3.1","message":"kubesolo version"}`
	p := ui.New()

	t.Run("a KubeSolo that reports its build keeps it", func(t *testing.T) {
		h := &host{layout: upgrade.NewLayout(offlineDataDir(t), ""), api: statusAPI(t, upgrade.Status{Version: "v1.3.2", Variant: "offline"})}
		v, err := upgradeVariant(p, h, "", fakeBinary(t, oldLine), "v1.3.2")
		if err != nil || v != "" {
			t.Errorf("no variant asked: %q, %v; want none sent", v, err)
		}
		v, err = upgradeVariant(p, h, "online", fakeBinary(t, oldLine), "v1.3.2")
		if err != nil || v != "online" {
			t.Errorf("online asked: %q, %v", v, err)
		}
	})

	t.Run("an older KubeSolo would switch an offline node to online", func(t *testing.T) {
		h := &host{layout: upgrade.NewLayout(offlineDataDir(t), ""), api: statusAPI(t, upgrade.Status{Version: "v1.3.1"})}
		_, err := upgradeVariant(p, h, "", fakeBinary(t, oldLine), "v1.3.1")
		if err == nil || !strings.Contains(err.Error(), "--offline-install") {
			t.Errorf("offline node, old KubeSolo: %v", err)
		}
		// Asking for the online build is the way through, and it is not sent:
		// the older KubeSolo refuses a request that names a build.
		v, err := upgradeVariant(p, h, "online", fakeBinary(t, oldLine), "v1.3.1")
		if err != nil || v != "" {
			t.Errorf("online asked of an old KubeSolo: %q, %v", v, err)
		}
	})

	t.Run("an older online KubeSolo upgrades as before", func(t *testing.T) {
		h := &host{layout: upgrade.NewLayout(t.TempDir(), ""), api: statusAPI(t, upgrade.Status{Version: "v1.3.1"})}
		v, err := upgradeVariant(p, h, "", fakeBinary(t, oldLine), "v1.3.1")
		if err != nil || v != "" {
			t.Errorf("online node, old KubeSolo: %q, %v", v, err)
		}
	})

	t.Run("without the API the installed build is asked for", func(t *testing.T) {
		h := &host{layout: upgrade.NewLayout(offlineDataDir(t), "")}
		v, err := upgradeVariant(p, h, "", fakeBinary(t, oldLine), "v1.2.0")
		if err != nil || v != "offline" {
			t.Errorf("no API, offline node: %q, %v", v, err)
		}
	})
}

func TestCheckVariant(t *testing.T) {
	for _, v := range []string{"", "online", "offline"} {
		if err := checkVariant(v); err != nil {
			t.Errorf("checkVariant(%q) = %v", v, err)
		}
	}
	if err := checkVariant("airgapped"); err == nil {
		t.Error("checkVariant accepted airgapped")
	}
}
