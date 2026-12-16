# Intel® TDX: the Agent Toolkit in one Trust Domain

[← Docs index](../README.md)

Run the whole Agent Toolkit, Kubernetes included, inside one Intel® Trust Domain Extensions (Intel® TDX) **Trust Domain (TD)**. A TD is a virtual machine whose memory the CPU encrypts, so the host (the operating system, the hypervisor, and whoever administers them) cannot read it. Before the install continues, the cluster proves to an external **Trustee** (the Confidential Containers attestation service) that it runs in a genuine TD. This check is called **attestation**.

This page covers what is specific to the Agent Toolkit: two settings, the checks after install, what is protected, and the known limits. It needs Toolkit Manager's Intel® TDX mode (`tdx_enabled`). Preparing the TDX host, the TD, and Trustee is documented once, in Toolkit Manager: [Intel® TDX attestation with an external Trustee](https://github.com/intel/toolkit-manager/blob/main/docs/configuration/tdx-attestation.md).

## How it fits together

```
TDX host (bare metal, TDX on in the BIOS)
└── one TD (memory encrypted by the CPU)
    └── single-node Kubernetes, installed by Toolkit Manager inside the TD
        ├── tdx-system:            tdx-attestation DaemonSet ── attests ──► Trustee (outside the cluster)
        ├── llm-inference:         qwen2-5-coder-14b, qwen3guard
        ├── litellm:               the API gateway
        └── agent-sandbox-system:  sandbox router and sandbox pods (plain containers inside the TD)
```

The TD is the only Kubernetes node. Everything on it, including the agent sandboxes, shares the TD's protection and the TD's kernel.

## Before you start

1. Prepare the host, the TD, and Trustee with [Intel® TDX attestation with an external Trustee](https://github.com/intel/toolkit-manager/blob/main/docs/configuration/tdx-attestation.md). Intel TDX needs a bare-metal host; nested virtualization is not supported.
2. Size the TD for the stack and the models you plan to run, for example an Ubuntu 24.04 TD built and started with Canonical's tools ([canonical/tdx](https://github.com/canonical/tdx), `run_td`) with 64 vCPUs and 256 GB of memory. The [Prerequisites](../getting-started/prerequisites.md) apply to the TD as they would to a server, including the disk space.
3. Inside the TD, follow the [single-node quickstart](../getting-started/quickstart.md) up to `install`. The TD is the one host.

## 1. Settings

Make these changes after `./toolkit_manager.sh init agent-toolkit` and before the first `install`.

### `env/local/global_config.yaml`: turn on TDX

```yaml
tdx_enabled: true
kbs_address: "http://<trustee-host-or-ip>:8080"
kubernetes_cpu_policy: "nri-balloons"   # the default: leave it
```

`tdx_enabled` and `kbs_address` are explained in the [Toolkit Manager guide](https://github.com/intel/toolkit-manager/blob/main/docs/configuration/tdx-attestation.md). Keep the default CPU policy, `nri-balloons`: it pins each model to its own CPUs, which model serving needs.

> [!WARNING]
> Do not switch to `kubernetes_cpu_policy: best-effort` for TDX. Without CPU pinning, each vLLM pod sees all CPUs of the TD under a small CPU quota, starts far more threads than it can run, and is throttled: its responses become many times slower. With the guardrail on (the default), every chat goes through the guard model first, so every chat slows down.

### `env/local/models.yaml`: give each model a fixed CPU count

Under `nri-balloons`, [`cpu: auto`](https://github.com/intel/inference-toolkit/blob/main/docs/configuration/catalog.md#cpu-auto) gives a model the free CPUs of one NUMA node. A TD started the standard way shows **one NUMA node**, whatever the host has, so a model with `cpu: auto` gets almost every free CPU of the TD. The pods installed after it then can't be scheduled ("Insufficient cpu"), and the install fails at the sandbox step.

So give every model you deploy in the TD a fixed `cpu` value instead of `auto`. This includes the default chat model `qwen2-5-coder-14b` (in `llm_services_autodeploy_models`), which comes with `cpu: auto`. Models that already have a fixed value, such as the guard model `qwen3guard`, keep it. Choose the values so that all models together leave room for the rest of the stack; the balloons policy also keeps some CPUs for the system (see [Limits](#limits-and-pitfalls)).

For example, for the default chat model in a TD with 64 vCPUs:

```yaml
  - name: qwen2-5-coder-14b
    model_id: Qwen/Qwen2.5-Coder-14B-Instruct
    category: llm
    cpu: 32          # was: auto
    # other fields unchanged
```

Change only the `cpu` line; keep the other fields as `init` wrote them.

**Already deployed with `cpu: auto`?** A deployed model keeps its CPU count when you re-run the install. Undeploy it, then deploy it again: the install redeploys the models in `llm_services_autodeploy_models`; deploy others with `./model-manager deploy <model>`.

```bash
./model-manager undeploy <model>
./toolkit_manager.sh install agent-toolkit
```

## 2. Install

```bash
./toolkit_manager.sh install agent-toolkit
```

Early in the install, the `tdx` step starts the `tdx-attestation` DaemonSet and waits until it has attested to Trustee. If attestation fails, the install stops there and prints the pod logs.

## 3. Check the install

Run these from the Toolkit Manager directory inside the TD, with `export KUBECONFIG=$(pwd)/env/local/kubeconfig.yaml`.

**1. Attestation passed.** The pod is `1/1 Running`, and its log shows the result:

```bash
kubectl -n tdx-system get pods
kubectl -n tdx-system logs ds/tdx-attestation -c tdx-attestation
# Expected in the log: TDX attestation passed: KBS resource retrieved successfully.
```

**2. The components are healthy.** Run `./toolkit_manager.sh validate agent-toolkit` ([Validate the stack](../faq-and-troubleshooting/validate.md)).

**3. A chat answers.** Use the `/v1/chat/completions` call in [Confirm it works](../getting-started/quickstart.md#5-confirm-it-works). The first chat after the model starts takes longer; see [Limits](#limits-and-pitfalls).

**4. A sandbox runs code and cannot see the TDX device.** Only the attestation pod gets the TD's attestation device, `/dev/tdx_guest`. Run the workstation example in [Agent sandbox → Run code from the SDK](../reference/agent-sandbox.md#4-run-code-from-the-sdk) with this command:

```python
result = sandbox.commands.run("python3 -c \"import os; print(os.path.exists('/dev/tdx_guest'))\"")
print(result.stdout)
# Expected: False
```

On the TD itself, `ls -l /dev/tdx_guest` shows the device.

## What is and isn't protected

The basic setup on this page protects the TD's memory. It does not protect the TD's disk or close the host's ways to log in. The [optional chapter: encrypted disks and no host logins](intel-tdx-encrypted-disks.md) closes most of those two; a known firmware gap remains (the last row).

| Threat | Basic setup | Why |
|---|---|---|
| The host reads the TD's memory (prompts, answers, model data, sandbox code at run time) | **Protected** | Intel TDX encrypts the TD's memory with a key the host never sees |
| The stack is installed outside a genuine TD by mistake | **Detected** | The install stops unless the attestation pod gets Trustee's test resource after attestation. This catches a misconfigured or non-TDX machine. It is a check, not a control against a malicious host: nothing in the stack depends on the test resource, and the evaluation Trustee speaks plain HTTP. With encrypted disks, the disk key is the control: a separate Trustee releases it only after attestation |
| The host reads or changes the TD's disk | **Not protected** | The TD's disk is a plain image file on the host. Model weights, databases, logs, and configuration on it are readable and changeable |
| The host logs in to the TD | **Not protected** | Canonical's TD image has default passwords and a console login, and the SSH key used to set up the TD is usually kept on the host |
| A sandbox escapes to the rest of the cluster | **Not protected by TDX** | Sandboxes are plain containers inside the TD. There is no virtual-machine boundary per sandbox, so an escape reaches the cluster inside the TD. The usual Kubernetes isolation applies ([Agent sandbox](../reference/agent-sandbox.md)) |
| The host stops or starves the TD | **Not protected** | Intel TDX protects confidentiality and integrity, not availability |
| The host boots the TD with a changed kernel, initrd or kernel command line | **Detected**, not prevented | Here the TD boots through its image's boot loader (Canonical's `run_td`). `RTMR2` covers the kernel, the initrd and the kernel command line, and Trustee checks it, so the install's attestation fails. Trustee doesn't check `mr_td` (the firmware), so a host that also boots its own firmware can present the expected `RTMR2`: as in the row above, a check, not a control. The encrypted-disk chapter boots the kernel directly instead, and the stock firmware then measures neither the kernel nor its command line: see its [known gap](intel-tdx-encrypted-disks.md#the-known-gap) |

## Limits and pitfalls

| Topic | What happens | What to do |
|---|---|---|
| First chat after a model starts | Can take a minute or two (model warm-up); later chats are much faster | Send one warm-up request after install or after a model restarts |
| Small TDs with `nri-balloons` | The balloons policy keeps CPUs for the system (12 vCPUs in a TD without SMT, the usual case; with SMT, all sibling threads) and needs at least 16 left for workloads on each node. Otherwise the install fails with "Insufficient CPUs remaining for workloads" | Give each TD at least 28 vCPUs without SMT, plus what your models need |
| Models deployed before `nri-balloons` | A model deployed while another CPU policy was active keeps running unpinned after you switch to `nri-balloons` | Undeploy and deploy the model again (as in [Settings](#envlocalmodelsyaml-give-each-model-a-fixed-cpu-count)) |
| NUMA | The TD shows one NUMA node. On host kernel 6.8 the TD's memory can be placed on any host NUMA node, not necessarily near the vCPUs that use it. A TD that spans several host NUMA nodes can run models slower than on bare metal | Performance only; protection is not affected |
| Docker Hub pull limit | Anonymous pulls from Docker Hub are rate-limited per public IP address. Behind a shared proxy, image pulls fail with `429 Too Many Requests` | Log in to Docker Hub, or pull through a registry mirror. With Toolkit Manager building Kubernetes, set Kubespray's `containerd_registries_mirrors` in `env/local/kubespray_extra.yml` before the first install (example below) |
| Trustee behind a proxy | The attestation pod uses the cluster's proxy settings. If Trustee is reachable only directly, attestation fails | Add the Trustee host to `no_proxy` ([Corporate proxy](proxy.md)) |

Registry mirror example for `env/local/kubespray_extra.yml` (replace the mirror with your own):

```yaml
containerd_registries_mirrors:
  - prefix: docker.io
    mirrors:
      - host: https://<your-registry-mirror>
        capabilities: ["pull", "resolve"]
        skip_verify: false
      - host: https://registry-1.docker.io
        capabilities: ["pull", "resolve"]
        skip_verify: false
```

## Next steps

- [Optional: encrypted disks and no host logins](intel-tdx-encrypted-disks.md)
- [Intel® TDX attestation with an external Trustee](https://github.com/intel/toolkit-manager/blob/main/docs/configuration/tdx-attestation.md): host, TD, and Trustee setup in Toolkit Manager
- [Agent sandbox](../reference/agent-sandbox.md): templates, warm pool, and the SDK
- [Troubleshooting](../faq-and-troubleshooting/troubleshooting.md): failed installs and pods

---

*Intel and the Intel logo are trademarks of Intel Corporation or its subsidiaries.*
