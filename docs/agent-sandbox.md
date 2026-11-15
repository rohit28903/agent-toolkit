# Agent Sandbox

Agent Sandbox provides **isolated, ephemeral Kubernetes pod environments** for
safe code execution by AI agents. Each sandbox is a fully isolated pod with its
own filesystem, network namespace, and process tree — the agent can run
arbitrary code, install packages, and write files without ever touching the host
or other workloads.

The implementation is based on
[kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox).

---

## Architecture

```
Agent (e.g. Coding Agent)
        │
        │  HTTP  (in-cluster DNS)
        ▼
sandbox-router-svc.agent-sandbox-system.svc.cluster.local:8080
        │
        │  creates SandboxClaim CR via Kubernetes API
        ▼
  agent-sandbox-controller  (agent-sandbox-system namespace)
        │
        │  spawns pod from SandboxTemplate spec
        ▼
  sandbox-claim-<id>  (pod in agent-sandbox-system namespace)
        │
        │  NetworkPolicy: allows ingress from app=sandbox-router
        │  in the SAME namespace only
        ▼
  python-runtime-sandbox — uvicorn on :8888
        POST /execute  {"command": "..."}  →  {stdout, stderr, exit_code}
```

**Key design points:**

- All components live in the **`agent-sandbox-system`** namespace so the
  controller-generated `NetworkPolicy` (which allows ingress only from pods
  labelled `app=sandbox-router` in the same namespace) applies correctly.
- The **sandbox-router** is the only component that calls the Kubernetes API —
  client pods (like the Coding Agent) need no RBAC of their own.
- All images are pulled from **published registries** — no local builds required.

---

## Deployed Components

| Component | Kind | Namespace | Image Source |
|---|---|---|---|
| `agent-sandbox-controller` | Deployment | `agent-sandbox-system` | `registry.k8s.io/agent-sandbox/agent-sandbox-controller:v1.0.10` |
| CRDs | ClusterScoped | — | `sandboxes`, `sandboxtemplates`, `sandboxclaims`, `sandboxwarmpools` (v1beta1) |
| `sandbox-router` | Deployment (×2) | `agent-sandbox-system` | `registry.k8s.io/agent-sandbox/sandbox-router-go:v1.0.10` |
| `sandbox-router-svc` | Service | `agent-sandbox-system` | ClusterIP :8080 |
| `python-sandbox-template` | SandboxTemplate CR | `agent-sandbox-system` | Uses `registry.k8s.io/agent-sandbox/python-runtime-sandbox:v1.0.10` |

---

## microVM Isolation with Kata Containers (kata-fc / kata-qemu)

By default a sandbox is an ordinary pod on the `runc` runtime: it is isolated by
namespaces and cgroups, but it **shares the host kernel** with every other
workload on the node. For untrusted, agent-generated code that may not be
enough — a kernel exploit escapes the sandbox.

[Kata Containers](https://github.com/kata-containers/kata-containers) closes that
gap by booting each pod inside its own lightweight virtual machine with its own
guest kernel. Two runtimes are supported here:

| RuntimeClass | Hypervisor | Notes |
|---|---|---|
| `kata-fc` | [Firecracker](https://github.com/kata-containers/kata-containers/tree/main/docs/design/arch-images#firecracker) | Minimal device model, ~125 ms boot. Requires the containerd **devmapper** snapshotter. |
| `kata-qemu` | QEMU | Broader device support (e.g. VFIO/device passthrough), heavier boot. Works with the default snapshotter. |

This follows the upstream
[firecracker-sandbox example](https://agent-sandbox.sigs.k8s.io/docs/use-cases/examples/firecracker-sandbox/),
but reuses the published `python-runtime-sandbox` image so the
`k8s-agent-sandbox` SDK keeps working unchanged — the only difference between
the two templates is `runtimeClassName`.

### Enable it

```yaml
# env/<name>/config.agent-toolkit.yaml
agent_sandbox_enabled: true   # required — Kata is an add-on, not a standalone component

# env/<name>/global_config.yaml
kata_containers_enabled: true
kata_runtime: "kata-fc"       # kata-fc | kata-qemu | both
```

```yaml
# env/<name>/global_config.yaml
kata_version: "4.2.0"         # kata-deploy Helm chart version (enterprise-ai-solutions default)
```

Kata is an **add-on to Agent Sandbox**: the `SandboxTemplate` it publishes needs
the agent-sandbox CRDs. With `kata_containers_enabled: true` and
`agent_sandbox_enabled: false` the Kata runtime classes are still installed, but no Kata
sandbox template or pool is created — the rest of the deployment is unaffected.

### Node prerequisites

| Requirement | Needed by | Handling |
|---|---|---|
| `/dev/kvm` (Intel VT-x on bare metal, or nested virtualisation on a VM) | both runtimes | `stat`; if missing, the playbook loads `kvm` plus `kvm_intel` (when the CPU exposes the `vmx` flag) and re-checks. If `vmx` is absent the host has no usable virtualisation — warn and skip. |
| containerd **devmapper** snapshotter in `ok` state | `kata-fc` only | **Auto-provisioned.** When `kata_runtime` includes `kata-fc`, the playbook sets up a loopback-backed thin-pool (`/var/lib/containerd/devmapper`, via a `containerd-devmapper.service` systemd unit so it survives reboots) and registers the snapshotter in `/etc/containerd/config.toml`, then restarts containerd — on each KVM-capable node. |

Firecracker cannot use overlayfs for the container rootfs — it needs the
devmapper snapshotter. Because the kata playbook runs **after** kubespray (which
regenerates `/etc/containerd/config.toml` on every fresh install), the feature
re-applies this configuration itself on every deploy, so `kata-fc` survives
fresh installs and works on brownfield clusters without any manual host setup.
The thin-pool defaults to a 100 GB sparse data file; to back it with a real
block device instead, pre-create a `containerd-thinpool` dm device and the
playbook will reuse it.

A missing prerequisite stops the Kata step with the fix in its message:

| Situation | Behaviour |
|---|---|
| No node exposes `/dev/kvm` | Stops: enable VT-x, or set `kata_containers_enabled: false` |
| `kata_runtime` is `kata-fc` or `both` but devmapper is not `ok` on any node | Stops: fix the thin-pool, or set `kata_runtime: kata-qemu` |
| Firecracker is on and devmapper is not `ok` on some nodes | Those nodes are not labelled for Kata (a label left by an earlier run is removed); the run warns and names them |
| `agent_sandbox_enabled: false` | Runtime classes are installed; no Kata sandbox template or pool |
| Invalid `kata_runtime` value | Stops, listing the valid values |

### What gets installed

| Resource | Kind | Namespace |
|---|---|---|
| `containerd-thinpool` + `containerd-devmapper.service` | devmapper thin-pool (kata-fc only, per KVM node) | host |
| `kata-deploy` | DaemonSet (upstream Helm chart) | `kube-system` |
| `kata-fc` / `kata-qemu` | RuntimeClass | cluster-scoped |
| `ei-kata-eligible=true` | Node label (only on nodes that passed the preflight) | — |
| `kata-sandbox-template` | SandboxTemplate CR | `agent-sandbox-system` |
| `kata-pool` (size 1) | SandboxWarmPool CR | `agent-sandbox-system` |

The chart is pulled from
`oci://ghcr.io/kata-containers/kata-deploy-charts/kata-deploy`. `kata-deploy`
installs the Kata binaries, guest kernel and rootfs image onto each node and
restarts containerd there, which is why the rollout wait is generous (15 min).

The warm pool is created **without** a readiness gate on purpose: a
virtualisation problem on a single node must not hang the stack deployment.
Check it with the verification commands below.

### Verification

```bash
kubectl get ds -n kube-system kata-deploy
kubectl get runtimeclass                                  # kata-fc and/or kata-qemu
kubectl get nodes -l ei-kata-eligible=true
kubectl get sandboxtemplate,sandboxwarmpool -n agent-sandbox-system

# Confirm a sandbox pod really runs on the Kata runtime
kubectl get pod -n agent-sandbox-system -l sandbox=kata \
  -o jsonpath='{.items[0].spec.runtimeClassName}{"\n"}'   # kata-fc
```

### Use it from the SDK

Only the warm pool changes:

```python
sandbox = client.create_sandbox(
    warmpool="kata-pool",
    namespace="agent-sandbox-system",
)
sandbox.connector.session.headers["Authorization"] = f"Bearer {token}"  # see Router token
try:
    # A microVM has its own guest kernel — this differs from `uname -r` on the host
    print(sandbox.commands.run("uname -r").stdout)
finally:
    sandbox.terminate()
```

### Troubleshooting

```bash
# kata-deploy install logs (per node)
kubectl logs -n kube-system -l name=kata-deploy --tail=100

# Why a kata sandbox pod is not running
kubectl describe pod -n agent-sandbox-system -l sandbox=kata
```

| Symptom | Cause / fix |
|---|---|
| `FailedCreatePodSandBox ... ENOENT` on a `kata-fc` pod | devmapper snapshotter not active on that node — check `systemctl status containerd-devmapper` and `ctr plugins ls \| grep devmapper`, or use `kata_runtime: "kata-qemu"` |
| Sandbox pod stuck `Pending` | No node carries both `ei-kata-eligible=true` and the `katacontainers.io/kata-runtime=true` label that the RuntimeClass selects; check `kubectl get nodes --show-labels` |
| `RuntimeClass 'kata-fc' was not created by kata-deploy` | The chart version does not ship the fc shim — check `kata_version` |
| Pod runs but `uname -r` matches the host | The pod landed on `runc`; confirm `spec.runtimeClassName` on the pod |

### Cleanup

```bash
kubectl delete sandboxwarmpool kata-pool -n agent-sandbox-system
kubectl delete sandboxtemplate kata-sandbox-template -n agent-sandbox-system
helm uninstall kata-deploy -n kube-system
```

> `kata-deploy` runs a cleanup hook on uninstall that removes the Kata artefacts
> and containerd configuration from each node.

To also remove the Firecracker devmapper thin-pool from a node (optional):

```bash
sudo systemctl disable --now containerd-devmapper.service
sudo rm -f /etc/systemd/system/containerd-devmapper.service /usr/local/bin/containerd-devmapper-setup.sh
sudo dmsetup remove containerd-thinpool
sudo rm -rf /var/lib/containerd/devmapper
# remove the "kata devmapper snapshotter (managed)" block from /etc/containerd/config.toml, then:
sudo systemctl restart containerd
```

---

## Confidential Sandboxes with Intel® TDX

A Kata sandbox has its own guest kernel, but the host and the cluster admin can still read its memory. A **TDX
sandbox** runs in an **Intel® TDX Trust Domain**: a VM whose memory the CPU encrypts, so the host can't read the
sandbox's memory. Inside the TD, the image is pulled by the guest itself, and `kubectl exec` / `kubectl logs` are
refused by the guest's agent policy. The requests that reach the sandbox through the router, and its answers, are
**not** protected yet: they travel as plain HTTP through the host (see [Limits](#limits)).

TDX sandboxes are an add-on to Agent Sandbox and need three enterprise-ai-solutions components: `kata_containers`
with a confidential runtime, `kyverno`, and `confidential_containers`, which publishes the **confidential-runtime
contract**: ConfigMap `kube-system/confidential-runtime` and the admission policies. Without TDX hardware, the
same flow runs in a normal VM with `kata-qemu-coco-dev` (for testing: **no memory protection**).

### Enable it

```yaml
# env/<name>/global_config.yaml
kata_containers_enabled: true
kata_runtime: "kata-qemu"
kata_confidential_runtime: "kata-qemu-tdx"      # or kata-qemu-coco-dev for testing
kyverno_enabled: true
confidential_containers_enabled: true
# Behind a load-balanced proxy (its name resolves to changing addresses), give its range:
# agent_sandbox_tdx_proxy_cidrs: ["10.1.192.0/24"]
```

Install the platform components first, then Agent Sandbox (`install agent-toolkit`, or
`install agent_sandbox --only`). The TDX template is applied only when the contract ConfigMap exists; otherwise
the run says so and skips it.

### What gets installed

| Resource | Kind | Namespace |
|---|---|---|
| `agent-sandbox-tdx`, labelled `confidential.intel.com/enforce=true` (the contract's policies apply) and Pod Security `restricted` | Namespace | — |
| `tdx-sandbox-template`: runtime class and initdata copied from the contract ConfigMap, `imagePullPolicy: Always`, 1 CPU / 1 Gi limit, `/scratch` (a RAM disk inside the TD) | SandboxTemplate CR | `agent-sandbox-tdx` |
| `tdx-pool` (size 1, `updateStrategy: Recreate`): when the template or the contract changes, idle sandboxes are replaced at once; claimed ones keep the contract they started with until they end. The pod spec carries the contract digest (`CONFIDENTIAL_INITDATA_DIGEST`) because the warm pool compares pod specs, not annotations | SandboxWarmPool CR | `agent-sandbox-tdx` |
| `tdx-sandbox-network`, for every pod in the namespace: ingress only from the sandbox-router; egress to public addresses, DNS, the `https_proxy` host and the contract's KBS (`kbsAddress`). The template carries the same rules, so the controller leaves the pod on cluster DNS and its copy, `tdx-sandbox-template-network-policy`, applies them to the template's pods; this one also covers any other pod in the namespace | NetworkPolicy | `agent-sandbox-tdx` |

The router and the controller already work across namespaces; nothing changes in `agent-sandbox-system`.

### Use it from the SDK

The warm pool and the namespace change:

```python
sandbox = client.create_sandbox(
    warmpool="tdx-pool",
    namespace="agent-sandbox-tdx",
)
sandbox.connector.session.headers["Authorization"] = f"Bearer {token}"  # see Router token
try:
    print(sandbox.commands.run("python3 -c 'print(6*7)'").stdout)
finally:
    sandbox.terminate()
```

### Verification

```bash
./es_auto_installer.sh validate agent_sandbox --only     # checks the template still matches the contract
kubectl get sandboxtemplate,sandboxwarmpool,pod -n agent-sandbox-tdx
kubectl get pod -n agent-sandbox-tdx -l sandbox=tdx \
  -o jsonpath='{.items[0].spec.runtimeClassName}{"\n"}'   # kata-qemu-tdx (or kata-qemu-coco-dev)
```

`kubectl exec` into a TDX sandbox fails with `ExecProcessRequest is blocked by policy`; that's expected.

### Limits

| Limit | Why / what to do |
|---|---|
| **Cost per sandbox** | Each TD reserves 2 GiB + 1 CPU on top of its requests (RuntimeClass overhead), and the number of TDs per node is capped by the TDX key slots. Size `agent_sandbox_tdx_warm_pool_size` accordingly |
| **The image lives in TD memory** | The TD unpacks the image into its own RAM (the python runtime image takes about 530 MiB). TD memory is 2 GiB + `agent_sandbox_tdx_memory_limit`; raise the limit for bigger images |
| **TDX protects memory, not I/O** | What the sandbox keeps in memory and on `/scratch` is encrypted. What it sends or receives (router requests and answers, its own network traffic, the image pull) passes through memory the host shares and can read: use TLS for anything sensitive |
| **No `kubectl exec`, `logs`, `cp`, `port-forward`** | Blocked by the guest's agent policy (port-forward isn't supported by Kata). Use the sandbox API through the router |
| **No volumes from the host** | PVCs, hostPath and NFS aren't shared into a TD, and the contract rejects them. `/scratch` is a RAM disk inside the TD (`emptyDir` `medium: Memory`), lost when the sandbox ends |
| **`/scratch` uses the sandbox's memory** | In a TD every file the code writes lives in the TD's memory (`/scratch` and `/tmp` alike). The first time the files and the workload together pass `agent_sandbox_tdx_memory_limit`, the TD's kernel stops the largest process (the sandbox server or the code it runs); the sandbox then restarts within seconds with its files kept, and what it held in memory is lost. After that, the kept files count only against the TD's memory, and `/scratch` holds at most about half of it (the guest's tmpfs default; past that, writes fail with "no space left"). Raise the limit for file-heavy work. A disk-backed `emptyDir` isn't used: Kata creates its encrypted disk as large as the node's filesystem, and the filesystem metadata it writes (~800 MiB for a 900 GB disk) counts against the `sizeLimit`, so the sandbox is evicted long before its files reach the limit |
| **The KBS is allowed by the contract's `kbsAddress`** | A TD attests to the KBS over the pod network. An in-cluster KBS (`https://<service>.<namespace>.svc…`) is allowed as that Service's pods and target port, a private IP address as that address and port; public addresses are allowed anyway. A KBS behind a private host name needs its range in `agent_sandbox_tdx_extra_egress_cidrs`. Re-run `install agent_sandbox` after the contract's KBS changes (the warm pool follows the new contract anyway) |
| **Image pull goes through the pod network** | The TD pulls its own image through `https_proxy`. A private registry or other private addresses need `agent_sandbox_tdx_extra_egress_cidrs` |
| **Proxy allowed by address** | NetworkPolicies can't name hosts, so the proxy is allowed by IP. **Set `agent_sandbox_tdx_proxy_cidrs`** to the proxy's range (ask the network team). Without it, the install allows every address the name returned over `agent_sandbox_tdx_proxy_lookups` lookups, plus the addresses an earlier install allowed (the list only grows). This is **best effort**: a load-balanced name can return one address only rarely and lookups miss it (seen with `proxy-dmz.intel.com`, an alias of the load-balanced `proxy-dmz.iglb.intel.com`). Install and `validate` print a WARNING in that mode, and `validate` also warns when a lookup now returns an address outside the rule. To drop addresses that are no longer used, set `agent_sandbox_tdx_proxy_cidrs` or delete `tdx-sandbox-network` and re-run the install |
| **Sandbox code can use the proxy** | The guest pull shares the pod's network, so the proxy rule also lets code in a TDX sandbox reach the internet (and whatever else the proxy forwards to) through the proxy. The other templates allow public addresses only, which on a proxy-only network means no internet. To narrow it, restrict what the proxy allows from these addresses, or point the TDs at an in-cluster pull proxy that only reaches the registry |
| **Cluster DNS** | TDX sandboxes use the cluster DNS (the other templates get public resolvers only), because the TD has to resolve the proxy and registry names. Code in the sandbox can look up cluster names but can't connect to private addresses |
| **Traffic to the sandbox is not encrypted** | Router → sandbox is plain HTTP through the host, so the host and the cluster admin can read the commands sent to a sandbox and its output. TLS that ends inside the TD needs keys released after attestation (not set up yet) |
| **Attestation** | Not set up yet: nothing proves to a secret store that a sandbox is a genuine TD before it gets secrets. Don't hand TDX sandboxes secrets that must be hidden from the cluster admin |
| **Contract changes** | If the contract is reinstalled with changed settings (new initdata), re-run `install agent_sandbox`; `validate` reports a stale template |

### Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Run says "skipping the TDX SandboxTemplate" | ConfigMap `kube-system/confidential-runtime` missing: install `confidential_containers` first |
| TDX pod `CrashLoopBackOff`, event `[CDH] ... Image Pull error ... error sending request` | The TD can't reach the registry. Check `https_proxy` (kata-deploy passes it to the guest); that `kubectl get pod -n agent-sandbox-tdx -o jsonpath='{..dnsPolicy}'` is `ClusterFirst`; that the proxy's current address (`getent ahostsv4 <proxy host>`) is in `kubectl get netpol tdx-sandbox-network -n agent-sandbox-tdx -o yaml` (if not, set `agent_sandbox_tdx_proxy_cidrs`); and add private registry CIDRs to `agent_sandbox_tdx_extra_egress_cidrs` |
| `validate` warns "resolves outside the sandbox egress rule" | The proxy name moved to an address the rule doesn't allow: set `agent_sandbox_tdx_proxy_cidrs` to the proxy's range and re-run `install agent_sandbox` |
| Warm pool has no pod; events say `denied request` | A policy of the contract rejected the pod: the event names the rule (e.g. stale initdata → re-run `install agent_sandbox`) |
| `validate` fails "doesn't match the confidential-runtime contract" | The contract changed after the template was applied: re-run `install agent_sandbox` |
| SDK call times out | The router can't reach the pod, or the TD is still booting (10–20 s): `kubectl get pod -n agent-sandbox-tdx` |
| Sandbox restarted, last state `Error` (exit code 137) after heavy file use | Out of memory inside the TD (it shows as `Error`, not `OOMKilled`, because the kill happens in the guest): files in `/scratch` count as memory. Raise `agent_sandbox_tdx_memory_limit` |

### Cleanup

`teardown agent_sandbox` deletes the `agent-sandbox-tdx` namespace and waits until its TD pods are gone, so the Kata
teardown (which refuses while Kata pods run) can follow. By hand:

```bash
kubectl delete namespace agent-sandbox-tdx
```

---

## Configuration

### Enable in `env/<name>/config.agent-toolkit.yaml`

```yaml
agent_sandbox_enabled: true
```

Set to `false` to skip deployment. On re-runs, if the `agent-sandbox-system` namespace
already exists the deployment is automatically skipped (resume mode).

> **Note:** resume mode is not available in this release.

### Version pin in `env/<name>/config.agent-toolkit.yaml`

```yaml
agent_sandbox_version: "v1.0.10"
```

This controls the version of official release manifests fetched from GitHub and
the image tags used for the runtime components. Update the version here to upgrade.

---

## Deployment

Agent Sandbox is deployed as part of the standard stack run using **Ansible**:

```bash
# env/<name>/config.agent-toolkit.yaml
agent_sandbox_enabled: true

./es_auto_installer.sh install agent-toolkit
```

The Ansible playbook runs 7 task groups:

| Task Group | Action |
|---|---|
| 1 | Prerequisites — Verify kubectl and cluster connectivity |
| 2 | Install core components via official manifest (CRDs + controller) |
| 3 | Wait for controller readiness |
| 4 | Deploy sandbox-router with staging image |
| 5 | Apply default SandboxTemplate and create default WarmPool (`python-pool`, size 5) |
| 6 | Final verification (pods ready, v1beta1 API available) |
| 7 | Cleanup temporary files |


## Verification

```bash
# All components should be Running
kubectl get pods -n agent-sandbox-system

# Confirm CRDs are registered (should show v1beta1)
kubectl get crd sandboxes.agents.x-k8s.io -o jsonpath='{.spec.versions[*].name}'
# Expected: v1beta1

# Check the SandboxTemplate exists
kubectl get sandboxtemplate -n agent-sandbox-system
# Expected: python-sandbox-template

# Check default WarmPool exists
kubectl get sandboxwarmpool -n agent-sandbox-system python-pool
# Expected: SIZE=5 and READY=5

# Verify controller deployment
kubectl get deployment -n agent-sandbox-system agent-sandbox-controller

# Verify router deployment
kubectl get deployment -n agent-sandbox-system sandbox-router

# Quick end-to-end health check via the router
kubectl port-forward -n agent-sandbox-system svc/sandbox-router-svc 8080:8080 &
curl -s http://localhost:8080/healthz
# {"status":"ok"}
```

---

## Default SandboxTemplate

The stack ships one template out of the box:
`charts/agent-sandbox/default-templates.yaml`

```yaml
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxTemplate
metadata:
  name: python-sandbox-template
  namespace: agent-sandbox-system
spec:
  service: true          # headless Service created per pod — required for SDK DNS mode
  podTemplate:
    spec:
      containers:
      - name: runtime
        image: registry.k8s.io/agent-sandbox/python-runtime-sandbox:v1.0.10
        imagePullPolicy: IfNotPresent
        ports:
        - name: api
          containerPort: 8888
          protocol: TCP
        resources:
          requests: { cpu: "250m", memory: "256Mi" }
          limits:   { cpu: "1000m", memory: "1Gi" }
        securityContext:
          allowPrivilegeEscalation: false
          runAsNonRoot: true
          runAsUser: 1000
          capabilities:
            drop: [ALL]
```

The `python-runtime-sandbox` image exposes a FastAPI server on port 8888:

```
POST /execute
Body: {"command": "<shell command>"}
Response: {"stdout": "...", "stderr": "...", "exit_code": 0}
```

---

## Adding a Custom SandboxTemplate

You can add any number of templates for different runtimes (Node.js, R, Java,
etc.) by creating a new `SandboxTemplate` CR.

### 1. Build and push your runtime image

The runtime image must expose:
- `POST /execute` → `{stdout, stderr, exit_code}` — same API as `python-runtime-sandbox`

For production deployments, push to your registry:

```bash
docker build -t your-registry.io/my-node-sandbox:v1.0 ./path/to/dockerfile-dir
docker push your-registry.io/my-node-sandbox:v1.0
```

For local (no-registry) development with Kind/Minikube, load into cluster:

```bash
# Kind
kind load docker-image your-registry.io/my-node-sandbox:v1.0

# Minikube
minikube image load your-registry.io/my-node-sandbox:v1.0
```

### 2. Create the SandboxTemplate manifest

```yaml
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxTemplate
metadata:
  name: node-sandbox-template
  namespace: agent-sandbox-system   # must match the namespace where sandboxes will be created
spec:
  service: true
  podTemplate:
    metadata:
      labels:
        # Keep sandboxes outside the ambient mesh, or their NetworkPolicy is not enforced
        istio.io/dataplane-mode: none
    spec:
      containers:
      - name: runtime
        image: your-registry.io/my-node-sandbox:v1.0
        imagePullPolicy: IfNotPresent   # or Always for frequent updates
        ports:
        - name: api
          containerPort: 8888
          protocol: TCP
        resources:
          requests: { cpu: "250m", memory: "256Mi" }
          limits:   { cpu: "1000m", memory: "1Gi" }
        securityContext:
          allowPrivilegeEscalation: false
          runAsNonRoot: true
          runAsUser: 1000
          capabilities:
            drop: [ALL]
```

### 3. Apply it

```bash
kubectl apply -f node-sandbox-template.yaml
kubectl get sandboxtemplate -n agent-sandbox-system
```

### 4. Use it from the SDK

The v1.0.10 SDK starts sandboxes from a warm pool, so add one for the template:

```bash
kubectl apply -f - <<'EOF'
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxWarmPool
metadata:
  name: node-pool
  namespace: agent-sandbox-system
spec:
  replicas: 1
  sandboxTemplateRef:
    name: node-sandbox-template
EOF
```

```python
sandbox = client.create_sandbox(
    warmpool="node-pool",
    namespace="agent-sandbox-system",
)
sandbox.connector.session.headers["Authorization"] = f"Bearer {token}"  # see Router token
```

---

## Using the SDK (`k8s-agent-sandbox`)

Install the **v1.0.10** SDK:

```bash
pip install k8s-agent-sandbox==1.0.10
```

> **Note**: v1.0.10 SDK is required for v1.0.10 agent-sandbox deployments due to API changes.

Official documentation: https://github.com/kubernetes-sigs/agent-sandbox/tree/main/clients/python/agentic-sandbox-client

### Router token

The sandbox router accepts only calls that carry a Kubernetes ServiceAccount token, and answers `401` to the rest. Any ServiceAccount token in the cluster is accepted:

```bash
export ROUTER_AUTH_TOKEN=$(kubectl create token default -n agent-sandbox-system)
```

The SDK has no router token setting. Add it to the sandbox's HTTP session right after `create_sandbox`, as the examples below do:

```python
token = os.environ["ROUTER_AUTH_TOKEN"]
sandbox.connector.session.headers["Authorization"] = f"Bearer {token}"
```

`commands.run()` starts the command without a shell. For `&&`, `|` or redirects, wrap the command in `sh -c "..."`.

### Network access from sandboxes

Sandbox code reaches public addresses only. Private ranges (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16`), the node, the Kubernetes API and cluster services are blocked, for Kata sandboxes too. Sandboxes resolve names through public DNS (`8.8.8.8`, `1.1.1.1`) and get no proxy settings, so on a network that blocks direct DNS or requires a proxy they have no outbound access.

### From outside the cluster (development / local testing)

Use **Tunnel Mode** — the SDK opens a `kubectl port-forward` automatically, or
you can port-forward manually and use **Direct Mode**.

**Option A — Tunnel Mode (auto port-forward):**

```python
import os

from k8s_agent_sandbox import SandboxClient
from k8s_agent_sandbox.models import SandboxLocalTunnelConnectionConfig

client = SandboxClient(
    connection_config=SandboxLocalTunnelConnectionConfig(
        router_namespace="agent-sandbox-system"
    )
)

sandbox = client.create_sandbox(
    warmpool="python-pool",
    namespace="agent-sandbox-system",
)
sandbox.connector.session.headers["Authorization"] = f"Bearer {os.environ['ROUTER_AUTH_TOKEN']}"
try:
    result = sandbox.commands.run("python3 --version")
    print(result.stdout)
finally:
    sandbox.terminate()
```

**Option B — Direct Mode (manual port-forward):**

```bash
# Terminal 1 — keep port-forward running
kubectl port-forward -n agent-sandbox-system svc/sandbox-router-svc 8080:8080
```

```python
import os

from k8s_agent_sandbox import SandboxClient
from k8s_agent_sandbox.models import SandboxDirectConnectionConfig

client = SandboxClient(
    connection_config=SandboxDirectConnectionConfig(
        api_url="http://localhost:8080"
    )
)

sandbox = client.create_sandbox(
    warmpool="python-pool",
    namespace="agent-sandbox-system",
)
sandbox.connector.session.headers["Authorization"] = f"Bearer {os.environ['ROUTER_AUTH_TOKEN']}"
try:
    result = sandbox.commands.run("echo 'Hello from Agent Sandbox!'")
    print(result.stdout)    # Hello from Agent Sandbox!

    # No shell by default: wrap && and pipes in sh -c
    result = sandbox.commands.run("sh -c \"echo shell-ok && echo piped | tr a-z A-Z\"")
    print(result.stdout)    # shell-ok / PIPED
finally:
    sandbox.terminate()
```

### From inside the cluster (agent pods)

Use **Direct Mode** with the sandbox-router's in-cluster DNS URL.
No RBAC changes are needed — the router handles all Kubernetes API calls.

```python
import os

from k8s_agent_sandbox import SandboxClient
from k8s_agent_sandbox.models import SandboxDirectConnectionConfig

client = SandboxClient(
    connection_config=SandboxDirectConnectionConfig(
        api_url="http://sandbox-router-svc.agent-sandbox-system.svc.cluster.local:8080"
    )
)

sandbox = client.create_sandbox(
    warmpool="python-pool",
    namespace="agent-sandbox-system",
)
sandbox.connector.session.headers["Authorization"] = f"Bearer {os.environ['ROUTER_AUTH_TOKEN']}"
try:
    result = sandbox.commands.run("python3 -c \"print('Hello from in-cluster sandbox!')\"")
    print(result.stdout)
finally:
    sandbox.terminate()
```

This is exactly how an agent using the sandbox executes code.

### Session sandbox pattern (stateful across calls)

For agents that need state to persist across multiple tool invocations
(installed packages, defined variables), create the sandbox once and reuse it:

```python
import os

from k8s_agent_sandbox import SandboxClient
from k8s_agent_sandbox.models import SandboxDirectConnectionConfig

_client = SandboxClient(
    connection_config=SandboxDirectConnectionConfig(
        api_url="http://sandbox-router-svc.agent-sandbox-system.svc.cluster.local:8080"
    )
)
_sandbox = None

def get_sandbox():
    global _sandbox
    if _sandbox is None or not _sandbox.is_active:
        _sandbox = _client.create_sandbox(
            warmpool="python-pool",
            namespace="agent-sandbox-system",
        )
        _sandbox.connector.session.headers["Authorization"] = f"Bearer {os.environ['ROUTER_AUTH_TOKEN']}"
    return _sandbox

# First call — installs package
get_sandbox().commands.run("pip install pandas")

# Second call — package is still available
result = get_sandbox().commands.run("python3 -c 'import pandas; print(pandas.__version__)'")
print(result.stdout)

# Clean up
get_sandbox().terminate()
_sandbox = None
```

---

## WarmPools (pre-warmed sandboxes)

WarmPools keep a set of sandbox pods pre-created and idle so agents receive a
sandbox instantly without waiting for pod scheduling and image pull.

```yaml
apiVersion: extensions.agents.x-k8s.io/v1beta1
kind: SandboxWarmPool
metadata:
  name: python-pool
  namespace: agent-sandbox-system
  labels:
    app: python-pool
spec:
  replicas: 3                      # number of pre-warmed pods to maintain
  sandboxTemplateRef:
    name: python-sandbox-template  # must exist in the same namespace
```

Apply:

```bash
kubectl apply -f warmpool.yaml
kubectl get sandboxwarmpool -n agent-sandbox-system
# NAME           SIZE   READY
# python-pool    5      5
```

When an agent calls `create_sandbox`, the controller assigns a pre-warmed pod
immediately and refills the pool in the background.

> WarmPool support is enabled by default via the official extensions manifest.

---

## Re-run Safety

| Operation | Behaviour |
|---|---|
| `agent_sandbox_enabled: true` on a running stack | Ansible playbook is idempotent; manifests are re-applied with `kubectl apply` (safe for upgrades) |
| Namespace already exists | Ansible creates namespace with `state: present` (idempotent) |
| Controller already running | Kubernetes applies manifests declaratively (no duplication) |
| Re-run | `./es_auto_installer.sh install agent-toolkit` again re-applies everything in place; running components are kept |

---

## Troubleshooting

### Pods not starting

```bash
# Check pod status
kubectl get pods -n agent-sandbox-system

# Check controller logs
kubectl logs -n agent-sandbox-system -l app.kubernetes.io/name=agent-sandbox

# Check router logs
kubectl logs -n agent-sandbox-system -l app=sandbox-router

# Describe failed pod
kubectl describe pod -n agent-sandbox-system <pod-name>
```

### Image pull errors

If using published images, ensure cluster has internet access:

```bash
# Test image pull
kubectl run test --rm -it --restart=Never --image=registry.k8s.io/agent-sandbox/python-runtime-sandbox:v1.0.10 -- echo "success"
```

For air-gapped environments, mirror images to your private registry and update variables in `env/<name>/config.agent-toolkit.yaml`.

### SDK connection errors

```bash
# Verify router is running
kubectl get svc -n agent-sandbox-system sandbox-router-svc

# Test router health
kubectl port-forward -n agent-sandbox-system svc/sandbox-router-svc 8080:8080 &
curl http://localhost:8080/healthz

# Check NetworkPolicy
kubectl get networkpolicy -n agent-sandbox-system
```

---

## Configuration Files

### Variables

`env/<name>/config.agent-toolkit.yaml`:
```yaml
agent_sandbox_namespace: "agent-sandbox-system"
agent_sandbox_router_image: "registry.k8s.io/agent-sandbox/sandbox-router-go:v1.0.10"
agent_sandbox_python_runtime_image: "registry.k8s.io/agent-sandbox/python-runtime-sandbox:v1.0.10"
```

Kata settings (`roles/kata_containers/defaults/main.yaml` in enterprise-ai-solutions, and the toolkit's `roles/agent_sandbox/defaults/main.yaml`):
```yaml
kata_namespace: "kube-system"
kata_chart_ref: "oci://ghcr.io/kata-containers/kata-deploy-charts/kata-deploy"
kata_node_label_key: "ei-kata-eligible"
kata_sandbox_template_name: "kata-sandbox-template"
kata_warm_pool_size: 1
```

Intel TDX sandbox settings (`roles/agent_sandbox/defaults/main.yaml`):
```yaml
agent_sandbox_tdx_namespace: "agent-sandbox-tdx"
agent_sandbox_tdx_template_name: "tdx-sandbox-template"
agent_sandbox_tdx_warm_pool_name: "tdx-pool"
agent_sandbox_tdx_warm_pool_size: 1
agent_sandbox_tdx_cpu_limit: "1"
agent_sandbox_tdx_memory_limit: "1Gi"     # the workload and its /scratch files
agent_sandbox_tdx_dns_cidrs: ["169.254.25.10/32"]
agent_sandbox_tdx_proxy_cidrs: []        # the https_proxy's range; set it behind a load-balanced proxy
agent_sandbox_tdx_proxy_lookups: 30      # used when proxy_cidrs is empty
agent_sandbox_tdx_extra_egress_cidrs: []
```

### Deployment Script

- **Role**: `roles/agent_sandbox/tasks/install.yaml` (Intel® Agent Toolkit)
- **Kata role**: `roles/kata_containers` (enterprise-ai-solutions, infrastructure layer)

### Templates

- **Default SandboxTemplate**: `charts/agent-sandbox/default-templates.yaml`
- **Kata SandboxTemplate**: `charts/agent-sandbox/kata-templates.yaml`
- **TDX SandboxTemplate**: `charts/agent-sandbox/tdx-templates.yaml` (applied by `roles/agent_sandbox/tasks/tdx.yaml`)
- **kata-deploy chart values**: `core/helm-charts/kata-deploy/values.yaml`

---

## References

- [kubernetes-sigs/agent-sandbox](https://github.com/kubernetes-sigs/agent-sandbox) — upstream controller
- [v1.0.10 Release Notes](https://github.com/kubernetes-sigs/agent-sandbox/releases/tag/v1.0.10)
- [v1.0.10 Migration Guide](https://github.com/kubernetes-sigs/agent-sandbox/blob/v1.0.10/docs/api-migration-guide.md)
- [k8s-agent-sandbox Python SDK README](https://github.com/kubernetes-sigs/agent-sandbox/tree/main/clients/python/agentic-sandbox-client/README.md)
- [PyPI: k8s-agent-sandbox](https://pypi.org/project/k8s-agent-sandbox/)
- [Agent Sandbox Documentation](https://agent-sandbox.sigs.k8s.io/docs/)
- [Firecracker sandbox example](https://agent-sandbox.sigs.k8s.io/docs/use-cases/examples/firecracker-sandbox/) — upstream microVM walkthrough
- [kata-containers/kata-containers](https://github.com/kata-containers/kata-containers) — Kata Containers runtime
- [Kata architecture: Firecracker](https://github.com/kata-containers/kata-containers/tree/main/docs/design/arch-images#firecracker) — fc shim design and devmapper requirement
- [kata-deploy Helm chart](https://github.com/kata-containers/kata-containers/tree/main/tools/packaging/kata-deploy/helm-chart) — chart values reference
