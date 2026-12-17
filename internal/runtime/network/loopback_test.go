package network

import "testing"

func TestLocalURL(t *testing.T) {
	if got, want := LocalURL("https", "", 6443, "/livez"), "https://127.0.0.1:6443/livez"; got != want {
		t.Errorf("no bind address: got %q, want %q", got, want)
	}
	if got, want := LocalURL("https", "10.1.0.1", 6443, "/livez"), "https://10.1.0.1:6443/livez"; got != want {
		t.Errorf("bind address: got %q, want %q", got, want)
	}
}
