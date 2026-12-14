# Intel® TDX: encrypted disks and no host logins

[← Intel® TDX](intel-tdx.md) · [← Docs index](../README.md)

This chapter is optional. It builds on [Intel® TDX](intel-tdx.md), where Kubernetes and the Agent Toolkit run in one Intel® TDX Trust Domain (TD). That setup encrypts the TD's memory. The TD's disks are still plain files on the host, and the host can log in to the TD. This chapter closes both gaps:

- **Encrypted disks.** The TD's root disk is encrypted with Intel's [Full Disk Encryption (FDE) tool](https://github.com/intel/confidential-computing.tee.tools/tree/main/full-disk-encryption). Its key is held by Trustee and released only to a TD that passes attestation with this image's exact measurements. The TD then encrypts its own data disk with a key that never leaves the TD.
- **No host logins.** No passwords, no console logins, no cloud-init, and SSH only with your own key. The host only relays your encrypted SSH session.

It takes about 1 hour beyond the basic setup. A full build, from the base image to a working Agent Toolkit, took about 2.5 hours in testing.

## What this protects and what it doesn't

The host is the server operator: whoever has root on the machine that runs the TD.

| Can the host … | Memory encryption only | With this chapter | Tested |
|---|---|---|---|
| read the TD's memory? | no | no | 0 hits of a marker in 257 GB of the TD's process memory |
| read the disk files? | **yes** | no | the same marker: 200 hits on a plain TD's disk; 0 hits in the encrypted root (30 GB) and data disk (400 GB) |
| change disk sectors without notice? | yes | no: integrity checks turn a changed sector into a read error | – |
| log in (SSH keys on the host, passwords, serial console)? | **yes** | no | all 84 private keys found on the host refused, no password method offered, no console prompt |
| boot a changed initrd to get the disk key? | – | no: Trustee refuses the key | refused |
| **boot its own kernel or kernel command line with the genuine initrd, and get the key?** | – | **yes: a known gap** | key released |
| roll a disk back to an older copy of itself? | yes | yes | – |
| stop the TD, or deny it CPU, network or disk? | yes | yes | – |

**The known gap.** Canonical's TDX firmware (`OVMF.tdx.fd` from `ovmf 2024.02-3+tdx1.0`) does not measure the kernel or its command line when QEMU boots the kernel directly, as FDE does. A host can keep the genuine initrd, which unlocks the disk, and boot its own kernel or add, for example, `init=/bin/sh` to the command line. Trustee still releases the key, and the host can then read the decrypted disks. Closing this gap needs a firmware that measures the kernel and command line in direct boot. This guide doesn't ship one yet. Until then, this chapter protects the disks against copying and against a changed initrd or firmware, but not against a host that boots its own kernel or command line.

The Agent Toolkit works the same inside the encrypted TD. Chat responses were about 10 to 15 % slower in testing: the integrity-checked disks cost time, and the models load from the data disk.

## How it works

1. On a **preparation host** that you trust, you harden a copy of the TD image, encrypt it, and store its disk key in Trustee.
2. Trustee's resource policy binds that key to the image's measurements.
3. On the TDX host, QEMU boots the TD with the firmware, kernel and initrd that FDE produced. Your KBS URL and the key id are enrolled into that firmware.
4. The FDE agent in the TD's initramfs gets a TD quote, sends it to Trustee, and gets the disk key back only if Trustee accepts it. The key is encrypted to a one-time key of the TD. The agent unlocks the root disk, and the TD boots on.
5. On its first boot, the TD encrypts its data disk itself (LUKS2 with integrity). The key is kept on the encrypted root disk.

The first boot of every new image is refused, because Trustee doesn't know its measurements yet. You read them from Trustee's log and approve them ([step 6](#6-approve-the-images-measurements)).

## Before you start

- **The basic setup works:** the TDX host, the quote service, and Trustee, as in [Intel® TDX](intel-tdx.md) and the platform's [Intel® TDX attestation guide](https://github.com/intel/enterprise-ai-solutions/blob/main/docs/configuration/tdx_attestation.md).
- **A preparation host** that you trust, not the TDX host: Ubuntu 24.04, root access, about 100 GB free, with `libguestfs-tools`, `qemu-utils` and `openssl`. The disk key is made here.
- **Trustee serves HTTPS.** The FDE agent pins the KBS certificate. The KBS must be reachable from the TD's network at boot.
- **Trustee admin access:** `kbs-client` from the same Trustee release, the KBS CA certificate, and the admin token. Tested with Trustee v0.23.0.
- **Your SSH key pair.** The private key stays on your workstation, never on the TDX host.
- **On the TDX host:** libvirt's `default` network (`virbr0`) running, QEMU's bridge helper allowed on it (`allow virbr0` in `/etc/qemu/bridge.conf`), and the host quote service on vsock port 4050 (Canonical's TDX host setup).
- The four files next to this page, in [`intel-tdx/`](intel-tdx/):

| File | Runs on | What it does |
|---|---|---|
| [`harden-image.sh`](intel-tdx/harden-image.sh) | preparation host | Removes the host's ways in from a copy of the image |
| [`make-encrypted-image.sh`](intel-tdx/make-encrypted-image.sh) | preparation host | Makes the key, encrypts the image with FDE, stores the key in Trustee |
| [`fde-resource-policy.rego`](intel-tdx/fde-resource-policy.rego) | Trustee | Releases each key only to its own image |
| [`encrypt-data-disk.sh`](intel-tdx/encrypt-data-disk.sh) | inside the TD | Encrypts the data disk on the first boot |

The commands below use these variables on the preparation host. Set them for your Trustee:

```bash
export KBS_URL=https://<trustee-host>:<kbs-port>
export KBS_CERT=/path/to/kbs-ca.crt
export KBS_ADMIN_TOKEN=/path/to/admin-token
export KBS_CLIENT=/path/to/kbs-client
```

Behind a proxy, add the Trustee host to `no_proxy`.

## 1. Build Intel's FDE tool and the base image

On the preparation host, follow the FDE guide's [preparation steps](https://github.com/intel/confidential-computing.tee.tools/tree/main/full-disk-encryption#prepare-uefi-firmware-and-td-image-on-preparation-host-and-workload-host) up to and including the base image: its dependencies, the FDE binaries, and Canonical's TD image. Don't run `fde-encrypt_image.sh` or `fde-kbs-store-key` yourself: step 3 does that part. In short:

```bash
git clone --recurse-submodules https://github.com/intel/confidential-computing.tee.tools.git fde
cd fde/full-disk-encryption
cargo build --release --manifest-path fde-binaries/Cargo.toml
sed -i "s/^TDX_SETUP_ATTESTATION=0$/TDX_SETUP_ATTESTATION=1/" canonical-tdx/setup-tdx-config
(cd canonical-tdx/guest-tools/image && sudo ./create-td-image.sh -v 24.04)
export FDE_DIR=$PWD
```

The base image is `canonical-tdx/guest-tools/image/tdx-guest-ubuntu-24.04-generic.qcow2`. It takes about 10 minutes.

Copy the firmware from the TDX host to the preparation host: `/usr/share/ovmf/OVMF.tdx.fd`. Use `OVMF.tdx.fd`, not `OVMF.fd`: only `OVMF.tdx.fd` lets the FDE agent read the enrolled KBS URL inside the TD.

```bash
export OVMF=/path/to/OVMF.tdx.fd
```

## 2. Remove the host's ways in

```bash
sudo ./harden-image.sh "$FDE_DIR/canonical-tdx/guest-tools/image/tdx-guest-ubuntu-24.04-generic.qcow2" \
  td-hardened.qcow2 ~/.ssh/id_ed25519.pub
```

The script hardens a copy and leaves the base image unchanged:

- `root` gets no password. The image's default user `tdx` is removed.
- Every console login prompt is masked.
- cloud-init is off. Otherwise the host could attach a seed disk that adds a password or a key.
- SSH accepts only your public key, only for `root`. The TD gets fresh SSH host keys.
- The initramfs powers off instead of opening a shell when it fails.
- The `qemu_fw_cfg` module is blocked, because fw_cfg is an unmeasured host input.
- The node's ports are closed to the host network. On the TD's network card, only SSH (22), HTTP (80), HTTPS (443), DHCP and ICMP come in.

It prints a check of the result and writes the TD's SSH host key to `td-hardened.qcow2.ssh_host_ed25519_key.pub`. Copy that file to your workstation: you pin it in [step 7](#7-boot-again-log-in-and-encrypt-the-data-disk).

## 3. Encrypt the image and store its key

```bash
sudo -E ./make-encrypted-image.sh td-hardened.qcow2 td-encrypted
```

It takes about 5 minutes. The script:

1. makes a 512-bit disk key and a key id `agtlk/fde/root-<16 hex digits>`, kept in `td-encrypted.secret/`
2. runs FDE's `fde-encrypt_image.sh` with a 30 GB root partition (`ROOT_SIZE=…GB` changes it)
3. stores the key in Trustee with `kbs-client`
4. writes `td-encrypted/` for the TDX host: `OVMF_FDE.fd`, `vmlinuz`, `initrd.img`, `td-fde.qcow2`, `td_boot_params.sh`, `key_id`, `SHA256SUMS`

It prints the key id. The key is never printed.

> [!IMPORTANT]
> `td-encrypted.secret/` holds the only copy of the disk key outside Trustee. Back it up offline, and never copy it to the TDX host. If Trustee loses the key and the backup is gone, the TD's disks can't be opened again.

FDE's own `fde-kbs-store-key` isn't used because it speaks the admin API of Trustee v0.15.

## 4. Bind the key to the image in Trustee

Edit [`fde-resource-policy.rego`](intel-tdx/fde-resource-policy.rego). In `fde_bindings`, replace `root-0123456789abcdef` with your key id's last part (the script printed it). Leave the measurements as placeholders for now. Upload the policy before the first boot: Trustee's sample default resource policy releases any resource to any TEE, including this key to any TD.

```bash
"$KBS_CLIENT" --url "$KBS_URL" --cert-file "$KBS_CERT" config --admin-token-file "$KBS_ADMIN_TOKEN" \
  set-resource-policy --policy-file fde-resource-policy.rego
```

What the policy does:

- `agtlk/fde/<id>` goes only to the TD bound to `<id>`. Its attestation result must be affirming, and its quote must show exactly the bound `mr_seam`, `mr_td`, `rtmr_0`, `rtmr_1` and `rtmr_2`. This is the same binding that FDE's `fde-kbs-store-key` makes.
- `default/key/1`, the platform's attestation test resource, goes to any approved TD. Delete this rule if this Trustee doesn't serve it.
- Everything else is refused.

> [!WARNING]
> The upload **replaces** the KBS's whole resource policy. If this Trustee serves other resources, add their rules to the file first.

The `approved_td` rule expects the attestation policy to grade an approved TD as hardware 2, configuration 2 and executables 3. If your attestation policy grades approved TDs differently, adjust that rule. The binding to the exact measurements doesn't depend on it.

## 5. Copy to the TDX host and boot

Copy `td-encrypted/` (not `td-encrypted.secret/`) to the TDX host and check it:

```bash
cd td-encrypted && sha256sum -c SHA256SUMS
truncate -s 400G td-data.img     # the data disk: a sparse file, encrypted by the TD itself in step 7
```

The data disk needs its full size free on the host: the integrity format in step 7 writes every sector.

The boot is FDE's `boot_td.sh` with these changes:

| Change | Why |
|---|---|
| `panic=-1` on the kernel command line | Any failure in the initramfs stops the TD at once. It doesn't open a shell on the serial console, which the host holds. |
| `-no-reboot` | A refused boot stops the TD instead of looping |
| No `vhost-vsock-pci` device | No extra channel into the TD. The quote service is reached by QEMU on the host side, which the TD doesn't see. |
| The data disk with serial `stackdata` | `encrypt-data-disk.sh` finds it by that serial |
| libvirt's `virbr0` network instead of QEMU user networking | The TD gets an address that you reach with `ssh -J` through the host. Nothing else forwards to it. |
| Sizes, process name, serial console to a log file, runs in the background | Operations |

Save this as `boot-td.sh` in `td-encrypted/` and run `sudo ./boot-td.sh`:

```bash
#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
. ./td_boot_params.sh
NAME=td-agtlk MEM=256G SMP=64 MAC=52:54:00:7d:00:c1
qemu-system-x86_64 \
  -accel kvm -cpu host -m "$MEM" -smp "$SMP" \
  -name "$NAME,process=$NAME,debug-threads=on" \
  -object '{"qom-type":"tdx-guest","id":"tdx","quote-generation-socket":{"type":"vsock","cid":"2","port":"4050"}}' \
  -object memory-backend-ram,id=mem0,size="$MEM" \
  -machine q35,kernel_irqchip=split,confidential-guest-support=tdx,hpet=off,memory-backend=mem0 \
  -bios "$OVMF_PATH" -kernel "$KERNEL_PATH" -initrd "$INITRD_PATH" \
  -append "root=/dev/mapper/$LABEL_DEV_ROOTFS_DEC console=ttyS0 cryptdevice=UUID=$UUID_PART_ROOTFS:$LABEL_DEV_ROOTFS_DEC td-boot-mode=TD_FDE_BOOT panic=-1" \
  -drive "file=$TD_IMAGE_PATH,if=none,id=virtio-disk0,format=qcow2" -device virtio-blk-pci,drive=virtio-disk0 \
  -drive "file=$PWD/td-data.img,format=raw,if=none,id=virtio-disk1,cache=none,aio=native" \
  -device virtio-blk-pci,drive=virtio-disk1,serial=stackdata \
  -device virtio-net-pci,netdev=nic0_td,mac="$MAC" \
  -netdev bridge,id=nic0_td,br=virbr0,helper=/usr/lib/qemu/qemu-bridge-helper \
  -no-reboot -nographic -nodefaults -vga none -pidfile "$PWD/$NAME.pid" \
  -chardev "socket,id=ser0,path=$PWD/$NAME-serial.sock,server=on,wait=off,logfile=$PWD/$NAME-serial.log" \
  -serial chardev:ser0 -daemonize
echo "started; serial log: $PWD/$NAME-serial.log"
```

Size the TD as in [Intel® TDX](intel-tdx.md). Tested: 64 vCPUs and 256 GB of memory. Then keep the command fixed: `rtmr_0` covers the TD's virtual hardware, so changing the memory, the vCPU count, the disks or the network card changes the measurements and needs a new approval (step 6). The kernel command line is measured in `rtmr_2`, so a host that drops `panic=-1` gets no key.

To stop the TD: `sudo kill "$(sudo cat td-agtlk.pid)"`.

## 6. Approve the image's measurements

The first boot is refused: Trustee doesn't know the image yet. The serial log `td-agtlk-serial.log` shows the refusal (`PolicyDeny`), and the TD stops. Read the TD's values from Trustee's attestation service (AS) and approve them:

1. **Turn on the AS debug log before the first boot.** With Trustee's Docker Compose setup, add `RUST_LOG=debug` to the `environment` of the `as` service in `docker-compose.yml`, then run `docker compose up -d as`.
2. **Boot the TD** ([step 5](#5-copy-to-the-tdx-host-and-boot)) and wait until it stops.
3. **Read the values** on the Trustee host. The AS logs one `claims = {…}` line per attestation, as JSON. This prints the fields you need from the latest one:

   ```bash
   docker compose logs --no-log-prefix as 2>&1 | grep -F 'claims = {' | tail -1 > td-claims.log
   python3 - td-claims.log <<'EOF'
   import json, sys
   line = open(sys.argv[1]).read()
   claims = json.loads(line.split("claims = ", 1)[1].split(", initdata claims = ", 1)[0])
   body = claims["quote"]["body"]
   for k in ("mr_seam", "mr_td", "rtmr_0", "rtmr_1", "rtmr_2", "xfam", "td_attributes", "mr_config_id"):
       print(f'"{k}": "{body[k]}",')
   EOF
   ```

   Check the boot time against the log line's timestamp, so that you approve your TD and not another one.
4. **Bind the key:** put `mr_seam`, `mr_td`, `rtmr_0`, `rtmr_1` and `rtmr_2` into the `fde_td_1` block of `fde-resource-policy.rego`, and upload it again (step 4).
5. **Approve the TD in the attestation policy's reference values**, so that `approved_td` holds. With an attestation policy that checks all eight fields, the reference values look like this (each a list: one entry per approved TD):

   ```json
   {
     "mr_seam": ["<mr_seam>"],
     "mr_td": ["<mr_td>"],
     "rtmr_0": ["<rtmr_0>"],
     "rtmr_1": ["<rtmr_1>"],
     "rtmr_2": ["<rtmr_2>"],
     "xfam": ["<xfam>"],
     "td_attributes": ["<td_attributes>"],
     "mr_config_id": ["<mr_config_id>"]
   }
   ```

   ```bash
   "$KBS_CLIENT" --url "$KBS_URL" --cert-file "$KBS_CERT" config --admin-token-file "$KBS_ADMIN_TOKEN" \
     set-reference-value --type sample --provenance-file refvals.json
   ```

   The upload replaces the whole set: keep the values of your other TDs in the file.
6. **Turn the AS debug log off again** (remove `RUST_LOG=debug`, `docker compose up -d as`).

Approve again whenever the measurements change: a new image (new key id: add a row to `fde_bindings`), a changed boot command, a new firmware, or a TDX module update (`mr_seam`).

## 7. Boot again, log in, and encrypt the data disk

Boot the TD again (`sudo ./boot-td.sh`). The serial log shows `Successfully retrieved k_rfs from Trustee KBS` and `LUKS device opened successfully`. Find the TD's address on the TDX host:

```bash
sudo virsh net-dhcp-leases default      # the row with MAC 52:54:00:7d:00:c1
```

On your workstation, pin the TD's host key from step 2 and log in through the host:

```bash
echo "agtlk-td $(cut -d' ' -f1,2 td-hardened.qcow2.ssh_host_ed25519_key.pub)" >> ~/.ssh/known_hosts_agtlk_td
ssh -J <admin>@<tdx-host> -o HostKeyAlias=agtlk-td -o UserKnownHostsFile=~/.ssh/known_hosts_agtlk_td \
  root@<td-address>
```

`ssh -J` connects to the TD through the host: the session is end-to-end encrypted between your workstation and the TD, and your key never touches the host. Pinning the host key means a host that answers in the TD's place is refused.

Inside the TD, before you install Kubernetes, copy [`encrypt-data-disk.sh`](intel-tdx/encrypt-data-disk.sh) in (for example with `scp -J`) and run it:

```bash
./encrypt-data-disk.sh          # checks, and shows what it would do
./encrypt-data-disk.sh --yes    # about 18 minutes for 400 GB
```

It formats the data disk as LUKS2 with integrity (`aes-xts-plain64` + `hmac-sha256`, 4096-byte sectors). The key is 64 random bytes in `/etc/luks/stackdata.key`, on the encrypted root disk. The script mounts the disk on `/data` and bind-mounts the directories of containerd, the kubelet, etcd and the local-path volumes onto it. Running it again only opens and mounts the disk.

## 8. Install the Agent Toolkit

Install the platform and the Agent Toolkit inside the TD as in [Intel® TDX](intel-tdx.md), working over the `ssh -J` session. Nothing in the install changes.

## Operate the TD without host logins

- **Log in:** only with your key, through the host (`ssh -J`, step 7). There is no console login and no password: if SSH breaks inside the TD, the way back is a new image.
- **Users** sign in to the Agent Toolkit as usual (Keycloak). The TD is on the host's private `virbr0` network: reach its gateway through the host, for example with an SSH tunnel or a host port forward to the TD's port 443. TLS ends inside the TD.
- **Restart** (also after a host reboot): run `boot-td.sh` again. The TD attests again and opens both disks without any input.
- **Updates:** packages inside the TD update as usual. The kernel and initrd don't: the TD always boots the `vmlinuz` and `initrd.img` from the build. For a new kernel, build, approve and move to a new image.
- **Losing the root disk loses the data disk:** its key lives on the root disk. Back up the data you need from inside the TD.
- **Undo the network rule** (inside the TD) if you need other ports from the host network: `systemctl disable --now agtlk-td-input.service`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Every boot is refused (`PolicyDeny`) | The values aren't approved, or the boot command changed since the approval. Repeat step 6. |
| The serial log shows `Failed to read KBS URL: VarNotFound` | The image was enrolled into `OVMF.fd`. Use `OVMF.tdx.fd` (step 1) and repeat step 3. |
| `fde-encrypt_image.sh` fails on the partition size | Give sizes as `30GB`, not `30G`. |
| `virt-customize` fails, or hangs in its network setup | libguestfs uses `passt` if it's installed. Remove `passt` from the preparation host. |
| `virt-customize` fails with `supermin exited with error status 1` | Run the scripts as root. |
| `ssh -J` reports a changed host key | Something other than your TD answered, or the image was rebuilt. Don't accept the key: check the TD and the pinned key. |

## Tested with

| Piece | Version |
|---|---|
| TDX host | Ubuntu 24.04, Canonical's TDX stack: kernel `6.8.0-1028-intel`, QEMU 8.2.2, `ovmf 2024.02-3+tdx1.0` (`OVMF.tdx.fd`), host quote service on vsock 4050 |
| TD image | Canonical's Ubuntu 24.04 TD image (tag `3.3`, from the FDE tool) |
| Intel FDE tool | [`intel/confidential-computing.tee.tools`](https://github.com/intel/confidential-computing.tee.tools) at `2a59d82` |
| Trustee | v0.23.0, with `kbs-client` v0.23.0 |
| TD | 64 vCPUs, 256 GB memory, 30 GB root, 400 GB data disk |

---

*Intel, the Intel logo, and other Intel marks are trademarks of Intel Corporation or its subsidiaries.*
