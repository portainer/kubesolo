package apiserver

import (
	"testing"

	"github.com/spf13/cobra"
	"k8s.io/kubernetes/cmd/kube-apiserver/app"
)

// The apiserver dials the kubelet for logs, exec and attach. kubernetes.nodeName
// need not resolve in DNS, so the node's IP must come before its host name, or
// those calls fail with "lookup <node>: server misbehaving".
func TestKubeletPreferredAddressTypesPutsInternalIPFirst(t *testing.T) {
	command := app.NewAPIServerCommand(nil)
	if err := (&service{}).configureAPIServerFlags(command); err != nil {
		t.Fatal(err)
	}

	const name = "kubelet-preferred-address-types"

	flag := command.Flags().Lookup(name)
	if flag == nil {
		t.Fatalf("%s: flag not found on the kube-apiserver command", name)
	}

	if got, want := flag.Value.String(), "[InternalIP,ExternalIP,Hostname]"; got != want {
		t.Errorf("%s = %q, want %q", name, got, want)
	}
}

// network.bindAddress narrows what the API server listens on. Left empty, the
// flag is not set and the upstream default of every interface stays.
//
// A bare command declaring the one flag stands in for the real one:
// app.NewAPIServerCommand can only be built once per process, and the test
// above already has.
func TestBindAddress(t *testing.T) {
	for _, tc := range []struct{ bindAddress, want string }{
		{"", "0.0.0.0"},
		{"10.1.0.1", "10.1.0.1"},
	} {
		command := &cobra.Command{}
		command.Flags().String("bind-address", "0.0.0.0", "")
		if err := (&service{bindAddress: tc.bindAddress}).configureAPIServerFlags(command); err != nil {
			t.Fatal(err)
		}

		if got := command.Flags().Lookup("bind-address").Value.String(); got != tc.want {
			t.Errorf("bindAddress=%q: bind-address = %q, want %q", tc.bindAddress, got, tc.want)
		}
	}
}
