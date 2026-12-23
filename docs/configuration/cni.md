# Container Network Interface (CNI)

KubeSolo ships with a built-in bridge CNI so a single node works out of the box. If you want a feature-rich CNI — NetworkPolicy enforcement, eBPF dataplane, observability — you can install one on top. This guide covers **Cilium**; the KubeSolo-specific notes at the top apply to any external CNI.

---

## Embedded bridge CNI: MTU auto-detection

The embedded bridge CNI auto-detects the MTU of the host's primary network interface and applies it to the `cni0` bridge and pod veth interfaces, so pod traffic doesn't silently fragment on hosts with a reduced MTU (VPN/tunnel/PPPoE links, some cloud secondary NICs). Override auto-detection with the `network.mtu` setting if needed (`sudo kubesoloctl config set network.mtu 1400`, then restart). See [Configuration file](config-file.md). The install script has no `--mtu` flag; set `KUBESOLO_MTU` at install time instead, as described in [Settings without an installer flag](../installation/flags.md#settings-without-an-installer-flag).

---

## Two things every external CNI must account for

KubeSolo differs from a stock Kubernetes node in two ways that affect CNI installation.

### 1. Custom CNI plugin directory

KubeSolo's containerd searches a **non-standard** directory for CNI plugin binaries:

| containerd setting | KubeSolo path | Stock default |
|---|---|---|
| Plugin binaries (`bin_dirs`) | `/var/lib/kubesolo/containerd/cni/plugins` | `/opt/cni/bin` |
| CNI config (`conf_dir`) | `/etc/cni/net.d` | `/etc/cni/net.d` |

The CNI **config** directory is the standard `/etc/cni/net.d`, so no override is needed there. But any CNI that drops its plugin binary into the default `/opt/cni/bin` will not be found, and pod sandbox creation fails with:

```
plugin type="cilium-cni" failed (add): failed to find plugin "cilium-cni" in path [/var/lib/kubesolo/containerd/cni/plugins]
```

The fix is to point the CNI's binary install path at KubeSolo's plugins directory.

### 2. No scheduler — set replicas to 1

KubeSolo has **no kube-scheduler**. A mutating webhook assigns every pod to the single node by patching `spec.nodeName` directly. This bypasses pod anti-affinity and the `PodFitsHostPorts` scheduling predicate, so any workload that expects the scheduler to spread replicas across nodes (or that uses host ports) will stack all its replicas onto the one node. Extra replicas that bind the same host port are rejected by the kubelet with the status **`NodePorts`**:

```
kube-system   cilium-operator-...-6b2mr   0/1   NodePorts   0   102s
kube-system   cilium-operator-...-jm9vp   1/1   Running     0   102s
```

For components like `cilium-operator` that default to multiple replicas, set the replica count to `1`.

---

## Cilium

Tested with Cilium `1.19.5` installed via the [Cilium CLI](https://docs.cilium.io/en/stable/gettingstarted/k8s-install-default/).

> **Resource requirements:** Cilium is heavy. KubeSolo will not run it on a 512MB device — the Cilium agent, Envoy, and operator alone exceed that budget. Run on a beefier machine for the best outcome.

### Install

```bash
cilium install --version 1.19.5 \
  --set cni.binPath=/var/lib/kubesolo/containerd/cni/plugins \
  --set operator.replicas=1
```

| Flag | Why it's needed on KubeSolo |
|---|---|
| `cni.binPath=/var/lib/kubesolo/containerd/cni/plugins` | Installs the `cilium-cni` binary where KubeSolo's containerd looks for it, instead of the default `/opt/cni/bin`. |
| `operator.replicas=1` | Single node has no scheduler; extra operator replicas land on the same node and fail the host-port check with status `NodePorts`. |

`cni.confPath` stays at its default (`/etc/cni/net.d`), which already matches KubeSolo.

### Applying the settings to an existing install

If Cilium is already installed, apply the same settings without reinstalling, then restart the agent so the binary is (re)copied:

```bash
cilium upgrade --reuse-values \
  --set cni.binPath=/var/lib/kubesolo/containerd/cni/plugins \
  --set operator.replicas=1

kubectl -n kube-system rollout restart ds/cilium
```

### Verify

```bash
cilium status --wait
kubectl -n kube-system get pods -l k8s-app=cilium
ls -l /var/lib/kubesolo/containerd/cni/plugins/cilium-cni   # binary in the right place
```

Expected: the `cilium` agent `1/1 Running`, exactly one `cilium-operator 1/1 Running`, and no pods stuck in `NodePorts`.

If earlier attempts left behind failed operator pods, clear them:

```bash
kubectl -n kube-system delete pod -l io.cilium/app=operator --field-selector status.phase=Failed
```

---

## kube-proxy-free: let Cilium implement Services

By default kube-proxy, compiled into the KubeSolo binary, implements Services and Cilium only carries pod traffic. Cilium can implement Services itself with its eBPF kube-proxy replacement, but only while kube-proxy is **not** running: the two keep independent NAT state, so running both on one node is not a supported steady state.

There is no kube-proxy DaemonSet to delete on KubeSolo, because kube-proxy is not deployed as a workload. Turn it off with the `kubernetes.kubeProxy.enabled` setting instead (`KUBESOLO_KUBE_PROXY=false` at install time).

### Switch over in this order

Install Cilium first, with kube-proxy still running, and only then turn kube-proxy off. Until Cilium's replacement is up, nothing translates a Service address, and CoreDNS reaches the API server through a Service of its own, so changing the order leaves the node without DNS.

```bash
# 1. Cilium installed and healthy, as above (kube-proxy still running).

# 2. Turn kube-proxy off.
sudo kubesoloctl config set kubernetes.kubeProxy.enabled false
sudo systemctl restart kubesolo

# 3. Give Services to Cilium. k8sServiceHost is the node IP: with kube-proxy
#    gone, the kubernetes Service's ClusterIP is not implemented by anything yet,
#    so the agent cannot find the API server through it.
NODE_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')
cilium upgrade --reuse-values \
  --set kubeProxyReplacement=true \
  --set k8sServiceHost="$NODE_IP" \
  --set k8sServicePort=6443

# 4. The rules the old kube-proxy process left behind stay in the kernel: neither
#    KubeSolo nor Cilium removes them. Which kind they are depends on the mode
#    KubeSolo picked for kube-proxy. iptables mode:
sudo iptables-save | grep KUBE-SVC       # empty once the rules are gone
#    nftables mode (Alpine, hosts without ip_tables): kube-proxy owns one table,
#    `kube-proxy`, in the ip family (ip6 too if IPv6 Services exist). Check, then
#    remove it on its own:
sudo nft list tables | grep kube-proxy
sudo nft delete table ip kube-proxy
sudo nft delete table ip6 kube-proxy     # only if the table is listed above
#    A reboot clears both kinds.
```

`cilium status --wait`, then verify the agent has taken over, and that Service
addresses resolve again:

```bash
kubectl -n kube-system exec ds/cilium -- cilium-dbg status | grep KubeProxyReplacement
# KubeProxyReplacement:   True   [eth0 (Direct Routing)]
kubectl -n kube-system exec ds/cilium -- cilium-dbg service list | head   # kube-dns and kubernetes ClusterIPs
kubectl run dns-check --rm -i --restart=Never --image=busybox:1.36 -- \
  nslookup kubernetes.default.svc.cluster.local
```

KubeSolo logs a warning at startup while `kubernetes.kubeProxy.enabled` is false, because nothing in the box implements Services any more. It is the expected state once Cilium replaces kube-proxy; it is a broken cluster until then.

### Two KubeSolo features to re-check after switching

- **LoadBalancer Services.** The built-in webhook still sets `EXTERNAL-IP` to the node IP, and Cilium programs a frontend for an ingress IP it finds on the Service, so a `LoadBalancer` Service should keep working — but verify one before relying on it: `curl` the node IP on the Service port after `kubectl get svc`. If you would rather have Cilium allocate and announce LoadBalancer IPs itself (Cilium LB IPAM with L2 announcements), set `network.loadBalancer.enabled=false`, and keep in mind that [d2k](d2k.md) requires the built-in webhook.
- **d2k.** Its Docker API is published through a LoadBalancer Service, so it falls under the point above.

### Going back

Set `kubernetes.kubeProxy.enabled` back to `true`, restart KubeSolo, and upgrade Cilium with `--set kubeProxyReplacement=false`. Both transitions drop existing connections: the old and the new NAT tables know nothing about each other.

The rules of whichever implementation you just turned off stay in the kernel until they are removed. A reboot clears both kinds — kube-proxy's iptables chains, or its `kube-proxy` nftables table — and is the simplest way to start from a clean kernel. Without one, check what is left:

```bash
sudo iptables-save | grep KUBE-SVC        # kube-proxy in iptables mode
sudo nft list tables | grep kube-proxy    # kube-proxy in nftables mode
```

The nftables side is kube-proxy's own table and can be deleted on its own with `sudo nft delete table ip kube-proxy` (plus `sudo nft delete table ip6 kube-proxy` if it is listed). The iptables side has no equally narrow command; Cilium's migration guide clears it with `sudo iptables-save | grep -v KUBE | sudo iptables-restore`, which drops every rule containing `KUBE`, including other software's.

---

## Kubeconfig note

If you hit `x509: certificate signed by unknown authority` when a CNI tool checks cluster reachability, the kubeconfig you are using likely carries a stale CA — KubeSolo regenerates its PKI (including the CA) when the node IP changes. Refresh it from the running node:

```bash
kubesoloctl kubeconfig fetch          # merges the current kubeconfig into ~/.kube/config
```
