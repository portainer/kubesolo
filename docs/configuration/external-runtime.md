# External Container Runtime

By default KubeSolo runs its own embedded containerd. Set `runtime.endpoint` to the CRI socket of a runtime the host manages, and KubeSolo attaches to that runtime instead of starting its own. This guide covers what the host must then provide, with **Kiri** as a worked example; containerd and CRI-O attach the same way.

---

## What changes

| | Embedded containerd (default) | External runtime |
|---|---|---|
| Starting, upgrading and configuring the runtime | KubeSolo | Host |
| OCI runtime and sandbox image, where the runtime uses them | KubeSolo | Host |
| CNI plugin binaries | KubeSolo | Host |
| CNI config, `/etc/cni/net.d/10-bridge.conflist` | KubeSolo | KubeSolo |
| Kernel modules and sysctls | KubeSolo | KubeSolo |
| System images such as CoreDNS | Images included in the build are imported from the binary | Pulled from the registry, unless already in the runtime |
| Cgroup driver | Detected from the host | Reported by the runtime, otherwise detected from the host |

Settings that configure the embedded containerd have no effect on an external runtime. This includes [registry configuration](registry.md) and [containerd drop-ins](containerd-drop-ins.md): use the runtime's own configuration instead.

`runtime.endpoint` is ignored when `kubesoloctl` runs KubeSolo in a container. See [kubesoloctl](../installation/kubesoloctl.md).

---

## Requirements

- A runtime that serves CRI v1 on a unix socket. KubeSolo accepts `unix:///path/to.sock` or an absolute path.
- The CNI plugins `bridge`, `host-local`, `portmap` and `loopback`, in the directory the runtime reads. This is usually `/opt/cni/bin`. KubeSolo logs a warning when they are missing from `/opt/cni/bin`.
- A runtime that reads its CNI config from `/etc/cni/net.d`. Runtimes load the first file in name order, so a file that sorts before `10-bridge.conflist` takes over pod networking.
- On an air-gapped node, every image in the runtime's own store before KubeSolo starts. The offline builds do not import their bundled images into an external runtime. With local storage enabled, this includes the `busybox` image that creates volumes.

To install the CNI plugins:

```bash
CNI_VERSION=v1.9.0
ARCH=arm64   # or amd64, arm, riscv64
curl -fsSLO "https://github.com/containernetworking/plugins/releases/download/${CNI_VERSION}/cni-plugins-linux-${ARCH}-${CNI_VERSION}.tgz"
sudo mkdir -p /opt/cni/bin
sudo tar -xzf "cni-plugins-linux-${ARCH}-${CNI_VERSION}.tgz" -C /opt/cni/bin ./bridge ./host-local ./portmap ./loopback
```

If you install another CNI on top, such as Cilium, leave its plugin path at the runtime's default. The `/var/lib/kubesolo/containerd/cni/plugins` path in [Installing a CNI](cni.md) applies only to the embedded containerd.

---

## Attach KubeSolo

With the runtime running, set its endpoint and restart KubeSolo:

```bash
sudo kubesoloctl config set runtime.endpoint unix:///run/crio/crio.sock
sudo systemctl restart kubesolo
```

Or edit `/etc/kubesolo/config.yaml`:

```yaml
runtime:
  endpoint: unix:///run/crio/crio.sock
```

Common endpoints:

| Runtime | Endpoint |
|---|---|
| containerd | `unix:///run/containerd/containerd.sock` |
| CRI-O | `unix:///run/crio/crio.sock` |
| Kiri | `unix:///run/kiri/cri.sock` |

### Switching an existing node

Containers keep running when the KubeSolo service stops, so those started by the embedded containerd can outlive the switch and run alongside their replacements. **Reboot the node** after you change `runtime.endpoint`, instead of only restarting KubeSolo.

Images are not carried over. The new runtime pulls them again, and images you loaded by hand must be loaded into it.

---

## Kiri

[Kiri](https://runkiri.com/kubernetes/) is a container runtime that serves CRI directly, without containerd, a shim or runc. It is in beta.

Tested with KubeSolo `1.3.2` and Kiri `0.3.4` on Ubuntu 26.04, arm64, with the embedded bridge CNI config.

> **Platform support:** Kiri node mode needs systemd, and its Linux packages cover amd64 and arm64 only. On 32-bit arm, riscv64, or a host with another init system, use the embedded containerd.

### Install

1. Install the CNI plugins, as shown in [Requirements](#requirements).

2. Install the engine-only package and turn on node mode. On Debian or Ubuntu:

   ```bash
   KIRI_VERSION=0.3.4
   ARCH=arm64   # or amd64
   curl -fsSLO "https://github.com/libracoder/kiri/releases/download/v${KIRI_VERSION}/kiri-lite_${KIRI_VERSION}_${ARCH}.deb"
   sudo dpkg -i "kiri-lite_${KIRI_VERSION}_${ARCH}.deb"
   sudo kiri node enable --yes
   ```

   `kiri node enable` stops any containers Kiri is already running.

3. Move Kiri's local web proxy off ports 80 and 443:

   ```bash
   sudo env HOME=/var/lib/kiri-daemon KIRI_SOCKET=/run/kiri/docker.sock \
     kiri domains set --http 18080 --https 18443
   sudo systemctl restart kiri
   ```

   Kiri listens on these ports on loopback by default. A pod with `hostNetwork: true` that binds port 80 or 443 on all addresses, such as an ingress controller, then fails with `Address in use`. Pods that use `hostPort` are not affected.

4. Attach KubeSolo:

   ```bash
   sudo kubesoloctl config set runtime.endpoint unix:///run/kiri/cri.sock
   sudo systemctl restart kubesolo
   ```

   On a node that already ran the embedded containerd, reboot instead. See [Switching an existing node](#switching-an-existing-node).

---

## Verify

```bash
kubectl get nodes -o wide
kubectl get pods -A
```

Expected: the node is `Ready`, its `CONTAINER-RUNTIME` column names the external runtime, for example `kiri://0.3.4`, and CoreDNS is `1/1 Running`.

KubeSolo also logs the runtime it attached to:

```bash
sudo journalctl -u kubesolo | grep "attached to host-managed container runtime"
```

---

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| Log: `waiting for the container runtime socket ... to appear` | The runtime is not running, or the endpoint is wrong. Start the runtime and check `runtime.endpoint`. |
| Log: `container runtime at ... is not answering yet` | The socket exists but does not answer CRI v1. Check the runtime's own log, and that its CRI support is enabled. |
| Log: `cni plugins ... were not found in /opt/cni/bin` | Install the plugins. If the runtime reads them from another directory, you can ignore the warning. |
| Pods stay in `ContainerCreating` | Run `kubectl describe pod`. A `failed to find plugin` or `plugin type="bridge" not found` event means the runtime cannot see the CNI plugins. |
| Pods cannot reach addresses outside the node | Run `sudo iptables -S FORWARD`. Docker sets the policy to `DROP`, and it stays after Docker stops. Disable Docker and reboot, or allow forwarding for the pod network. |
| A `hostNetwork` pod fails with `Address in use` on Kiri | Move Kiri's proxy ports, as shown in step 3 of [Install](#install). |

---

## Going back to the embedded containerd

```bash
sudo kubesoloctl config set runtime.endpoint ""
```

Stop and disable the external runtime, then reboot the node.

Uninstalling KubeSolo removes its CNI config and leaves the external runtime, its images and the CNI plugin binaries in place.
