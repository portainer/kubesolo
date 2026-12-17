package network

import (
	"net"
	"strconv"
)

// LoopbackURL is the URL of path on a component listening on loopback at port,
// as KubeSolo reaches its own components for health checks.
func LoopbackURL(scheme string, port int, path string) string {
	return LocalURL(scheme, "", port, path)
}

// LocalURL is the URL of path on a component of this node listening at port:
// at bindAddress when the component listens on that one address only, and on
// loopback when bindAddress is "", meaning it listens on every interface.
func LocalURL(scheme, bindAddress string, port int, path string) string {
	if bindAddress == "" {
		bindAddress = "127.0.0.1"
	}
	return scheme + "://" + net.JoinHostPort(bindAddress, strconv.Itoa(port)) + path
}
