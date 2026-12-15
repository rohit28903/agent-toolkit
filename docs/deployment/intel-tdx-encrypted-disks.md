# Intel® TDX: encrypted disks and no host logins

[← Intel® TDX](intel-tdx.md) · [← Docs index](../README.md)

This chapter is optional. It builds on [Intel® TDX](intel-tdx.md), where Kubernetes and the Agent Toolkit run in one Intel® TDX Trust Domain (TD), with Toolkit Manager's Intel® TDX mode (`tdx_enabled`, see Toolkit Manager's [Intel® TDX attestation guide](https://github.com/intel/toolkit-manager/blob/main/docs/configuration/tdx-attestation.md)). That setup encrypts the TD's memory. The TD's disks are still plain files on the host, and the host can log in to the TD. This chapter closes most of both gaps. One firmware gap remains: see [The known gap](#the-known-gap).

- **Encrypted disks.** The TD's root disk is encrypted with Intel's [Full Disk Encryption (FDE) tool](https://github.com/intel/confidential-computing.tee.tools/tree/main/full-disk-encryption). Its key is held by a Trustee for the disk keys and released only to a TD that passes attestation with this image's measurements. The TD then encrypts its own data disk with a key that never leaves the TD.
- **No host logins.** No passwords, no console logins, no cloud-init, and SSH only with your own key. The host only relays your encrypted SSH session.

It takes about 1 hour beyond the basic setup. A full build, from the base image to a working Agent Toolkit, took about 2.5 hours in testing.

## What this protects and what it doesn't

The host is the server operator: whoever has root on the machine that runs the TD.

| Can the host … | Memory encryption only | With this chapter | Tested |
|---|---|---|---|
| read the TD's memory? | no | no | 0 hits of a marker in 257 GB of the TD's process memory |
| read the disk files? | **yes** | no, except through the known gap | the same marker: 200 hits on a plain TD's disk; 0 hits in the encrypted root (30 GB) and data disk (400 GB) |
| change disk sectors without notice? | yes | no, except through the known gap and except putting back an older copy of a sector: integrity checks turn a changed sector into a read error | – |
| log in (SSH keys on the host, passwords, serial console)? | **yes** | no, except through the known gap | every private key found on the host refused, no password method offered, no console prompt |
| boot a changed initrd to get the disk key? | – | no: Trustee refuses the key | refused |
| **boot its own kernel or kernel command line with the genuine initrd, and get the key?** | – | **yes: the known gap** | key released |
| roll a disk back to an older copy of itself? | yes | yes | – |
| stop the TD, or deny it CPU, network or disk? | yes | yes | – |

### The known gap

Canonical's TDX firmware (`OVMF.tdx.fd` from `ovmf 2024.02-3+tdx1.0`) does not measure the kernel or its command line when QEMU boots the kernel directly, as FDE does. Attestation sees the firmware and the initrd, nothing else of the boot. The basic setup isn't affected in the same way: it boots through the image's boot loader, where `RTMR2` covers the kernel, the initrd and the command line ([Intel® TDX](intel-tdx.md#what-is-and-isnt-protected)). A host can keep the genuine initrd, which unlocks the root disk, and boot its own kernel, or the genuine kernel with its own command line. For example, `init=/bin/sh` gives the host a root shell on the serial console once the root disk is open. Trustee still releases the key.

From there the host can read and change both disks (the data disk's key, `/etc/luks/stackdata.key`, is on the root disk) and add its own logins. So against such a host, `panic=-1`, the masked consoles and the SSH rules don't help either.

Closing this gap needs a firmware that measures the kernel and command line in direct boot. This guide doesn't ship one yet. Until then, this chapter protects:

- the disks against a host that copies the disk files
- the disk key against a changed initrd or firmware
- the logins against a host that boots the TD as built

It doesn't protect against a host that boots its own kernel or command line.

### What you trust

- **The preparation host**, where the disk key is made. **The Trustee host** for the disk keys. **Your workstation**, which holds the SSH key.
- **The first boot of each image.** The measurements you approve in [step 6](#6-approve-the-images-measurements) come from a boot that the host runs:
  - `rtmr_2` (the initrd) can be checked against your build: `make-encrypted-image.sh` computes it.
  - `mr_seam` (the TDX module), `mr_td` (the firmware), `rtmr_0` (the firmware's configuration and the TD's virtual hardware) and `rtmr_1` can't be checked against the build with this guide's tools. You trust that the host booted the TD as built for that first boot.
  - `mr_seam`, `mr_td` and `rtmr_1` change only with a new TDX module or firmware: compare them with the values of TDs you approved before on the same host.
- **systemd's confidential-VM check.** systemd 255 in the TD can read system credentials, such as SSH keys or `tmpfiles` rules, from SMBIOS tables. The host sets them, and attestation doesn't measure them. systemd skips them in a confidential VM (it detects Intel TDX). This guide relies on that check, which wasn't tested live. The other such channel, `fw_cfg`, is closed by `harden-image.sh`.

The Agent Toolkit works the same inside the encrypted TD. Chat responses were from about as fast to about 15 % slower in testing (two encrypted TDs): the integrity-checked disks cost time, and the models load from the data disk.

## How it works

1. **Two Trustees.** The platform's evaluation Trustee, from Toolkit Manager's guide, stays as it is: plain HTTP, and only the test resource that the install checks. A second Trustee, which this chapter sets up, holds only the disk keys. It serves HTTPS with its own CA, which the FDE agent pins in the image.
2. On a **preparation host** that you trust, you harden a copy of the TD image, encrypt it, and store its disk key in the disk-key Trustee. Its resource policy binds each key to one image's measurements.
3. On the TDX host, QEMU boots the TD with the firmware, kernel and initrd that FDE produced. Your KBS URL and the key id are enrolled into that firmware.
4. The FDE agent in the TD's initramfs gets a TD quote, sends it to the disk-key Trustee, and gets the disk key back only if Trustee accepts it. The key is encrypted to a one-time key of the TD. The agent unlocks the root disk, and the TD boots on.
5. On its first boot, the TD encrypts its data disk itself (LUKS2 with integrity). The key is kept on the encrypted root disk.

The first boot of every new image is refused, because Trustee doesn't know its measurements yet. You read them from Trustee's log and approve them ([step 6](#6-approve-the-images-measurements)).

The platform's evaluation Trustee isn't made HTTPS: its attestation pod can't take a CA certificate today. Its attestation at install time checks that the stack runs in a genuine TD. It is a check against misconfiguration, not a control against a malicious host: nothing depends on its test resource. The control is the disk key, and it comes only from the disk-key Trustee.

## Before you start

- **The basic setup works:** the TDX host, the quote service, the platform's Trustee and Toolkit Manager's Intel® TDX mode, as in [Intel® TDX](intel-tdx.md) and Toolkit Manager's [Intel® TDX attestation guide](https://github.com/intel/toolkit-manager/blob/main/docs/configuration/tdx-attestation.md).
- **A preparation host** that you trust, not the TDX host:
  - Ubuntu 24.04, root access
  - about 100 GB free: the base image, the hardened copy, and twice the root size while step 4 runs
  - `libguestfs-tools`, `qemu-utils`, `openssl` and `git`
  - the disk key is made here. FDE takes the key on its command line, which every local user can read in `/proc`. So use a host with no other users, or hide other users' processes (`sudo mount -o remount,hidepid=invisible /proc`)
- **A Trustee host for the disk keys:**
  - Podman with its `netavark` network backend (tested), or Docker. The three containers find each other by name, which Podman's older CNI backend doesn't provide: the script checks `podman info --format '{{.Host.NetworkBackend}}'` and stops otherwise
  - reachable from the TD's network at every boot, on the KBS port (8443 by default). Allow that port only from the TDX host's address (the TD's traffic leaves through it) and your admin host. Ports that Podman or Docker publish can bypass `ufw` and similar host firewalls: check the effective rules, or filter in the network in front of the host
  - able to reach Intel's PCS (or your PCCS) for the quote collateral
  - `python3`, to read the TD's values in step 6
  - it can be the host of the platform's Trustee
- **Your SSH key pair.** The private key stays on your workstation, never on the TDX host.
- **On the TDX host:**
  - libvirt's `default` network (`virbr0`) running
  - QEMU's bridge helper allowed on it (`allow virbr0` in `/etc/qemu/bridge.conf`)
  - the host quote service on vsock port 4050 (Canonical's TDX host setup)
- **The helper files** next to this page, in [`intel-tdx/`](intel-tdx/). Clone this repository on the preparation host and on the Trustee host:

  ```bash
  git clone https://github.com/intel/agent-toolkit.git
  export TDX_DOCS=$PWD/agent-toolkit/docs/deployment/intel-tdx
  ```

| File | Runs on | What it does |
|---|---|---|
| [`setup-disk-trustee.sh`](intel-tdx/setup-disk-trustee.sh) | Trustee host | Starts the disk-key Trustee over HTTPS, with its own CA and admin token |
| [`fde-attestation-policy.rego`](intel-tdx/fde-attestation-policy.rego) | disk-key Trustee | Grades a TD by its approved measurements |
| [`fde-resource-policy.rego`](intel-tdx/fde-resource-policy.rego) | disk-key Trustee | Releases each key only to its own image |
| [`harden-image.sh`](intel-tdx/harden-image.sh) | preparation host | Removes the host's ways in from a copy of the image |
| [`make-encrypted-image.sh`](intel-tdx/make-encrypted-image.sh) | preparation host | Makes the key, encrypts the image with FDE, uploads the resource policy and then stores the key in Trustee |
| [`encrypt-data-disk.sh`](intel-tdx/encrypt-data-disk.sh) | inside the TD | Encrypts the data disk on the first boot |

## 1. Set up the disk-key Trustee

### Get `kbs-client`

`kbs-client` is Trustee's admin client. Build it from Trustee v0.23.0 (commit `564a3ba`), the release of the images that `setup-disk-trustee.sh` runs. Build it on the preparation host, or on any host you use for Trustee admin. It needs Rust, plus `protobuf-compiler`, `libtss2-dev`, `pkg-config`, `libssl-dev` and `clang`:

```bash
git clone https://github.com/confidential-containers/trustee.git
cd trustee && git checkout v0.23.0
cargo build --release -p kbs-client --no-default-features --features tdx-attester
export KBS_CLIENT=$PWD/target/release/kbs-client
```

This is the tested build: it ran in the `rust:1.95-bookworm` container.

### Start Trustee

On the Trustee host, give the IP address or DNS name that the TD uses to reach it:

```bash
sudo -E "$TDX_DOCS/setup-disk-trustee.sh" <trustee-host-or-ip>
```

The script starts Trustee v0.23.0 (the release images of the KBS, the attestation service (AS) and the reference value provider (RVPS), pinned by digest) under Podman, in `/opt/disk-trustee`. Only the KBS is published on the host, on HTTPS port 8443. `KBS_PORT`, `TRUSTEE_DIR` and `CTR=docker` change that; `--help` lists all settings. It makes, once:

- **a CA and the KBS's HTTPS certificate** for the name you gave: `keys/kbs-ca.crt` is the CA. The FDE agent pins it in each image, and `kbs-client` uses it.
- **an admin key and the admin token**, `keys/admin-token`. The token is a JWT signed with that key, valid for 1 year. Whoever has it can read and change everything in this Trustee: protect it like the disk keys.
- **the key that the AS signs its attestation results with**, trusted by the KBS.

The private keys stay in `keys/` on the host. Each container gets only the files it needs: the AS its signing key and certificate chain, the KBS its HTTPS key and certificate, that chain and the admin public key. The admin key and the two CA keys are in no container.

The script leaves the platform's Trustee alone. Run it again with the same name at any time: it keeps the keys, policies, reference values and resources, and recreates the containers.

Copy `keys/kbs-ca.crt` and `keys/admin-token` to the preparation host (for example to `~/disk-trustee/`, mode 600). The commands below use these variables on the preparation host:

```bash
export KBS_URL=https://<trustee-host-or-ip>:8443
export KBS_CERT=~/disk-trustee/kbs-ca.crt
export KBS_ADMIN_TOKEN=~/disk-trustee/admin-token
: "${KBS_CLIENT:?build kbs-client first}"   # set in "Get kbs-client" above
kbs() { "$KBS_CLIENT" --url "$KBS_URL" --cert-file "$KBS_CERT" config --admin-token-file "$KBS_ADMIN_TOKEN" "$@"; }
```

Behind a proxy, add the Trustee host to `no_proxy`.

### Upload the policies before any key is stored

Trustee's default resource policy releases every resource to any TEE. So the binding resource policy must be in Trustee **before** step 4 stores the disk key. Upload it now, together with the attestation policy:

```bash
mkdir -m 700 -p ~/td-build && cd ~/td-build
cp "$TDX_DOCS/fde-resource-policy.rego" .      # your copy: you add each image's row in step 6
cp "$TDX_DOCS/fde-attestation-policy.rego" .   # your copy: edit it here if you need the OutOfDate rule (below)
export RESOURCE_POLICY=$PWD/fde-resource-policy.rego
kbs set-attestation-policy --type rego --id default_cpu --policy-file fde-attestation-policy.rego
kbs set-resource-policy --policy-file "$RESOURCE_POLICY"
```

`make-encrypted-image.sh` enforces the order: it needs `RESOURCE_POLICY` and uploads that file again right before it stores a key. If the upload fails, it stores no key.

- **The attestation policy** ([`fde-attestation-policy.rego`](intel-tdx/fde-attestation-policy.rego)) grades a TD as approved (hardware 2, configuration 2, executables 3) only if all of these hold:
  - its quote is genuine, and Intel reports its TCB as `UpToDate`
  - it is not a debug TD
  - all eight measurements are in the reference values you approve in step 6

  If Intel reports your platform as `OutOfDate` and you accept that until you update it, the file has a commented rule for it: turn it on in your copy and upload it again.
- **The resource policy** ([`fde-resource-policy.rego`](intel-tdx/fde-resource-policy.rego)) releases `agtlk/fde/<id>` only to an approved TD whose quote shows exactly the `mr_seam`, `mr_td`, `rtmr_0`, `rtmr_1` and `rtmr_2` bound to `<id>`. This is the same binding that FDE's `fde-kbs-store-key` makes. Everything else is refused. The placeholder row releases nothing, and neither does a row that lacks one of the five values.

> [!WARNING]
> Each upload **replaces** the KBS's whole resource policy, the one in step 4 too. Keep all your rows in the one file, and give that file as `RESOURCE_POLICY` for every image.

## 2. Build Intel's FDE tool and the base image

On the preparation host, follow the FDE guide's [preparation steps](https://github.com/intel/confidential-computing.tee.tools/tree/main/full-disk-encryption#prepare-uefi-firmware-and-td-image-on-preparation-host-and-workload-host) up to and including the base image: its dependencies, the FDE binaries, and Canonical's TD image. Use the tested commit `2a59d82`. Don't run `fde-encrypt_image.sh` or `fde-kbs-store-key` yourself: step 4 does that part. In short:

```bash
git clone https://github.com/intel/confidential-computing.tee.tools.git fde
cd fde && git checkout 2a59d82 && git submodule update --init --recursive
cd full-disk-encryption
cargo build --release --manifest-path fde-binaries/Cargo.toml
sed -i "s/^TDX_SETUP_ATTESTATION=0$/TDX_SETUP_ATTESTATION=1/" canonical-tdx/setup-tdx-config
(cd canonical-tdx/guest-tools/image && sudo ./create-td-image.sh -v 24.04)
export FDE_DIR=$PWD
```

The base image is `canonical-tdx/guest-tools/image/tdx-guest-ubuntu-24.04-generic.qcow2`. It takes about 10 minutes.

Copy the firmware from the TDX host to the preparation host. Use `OVMF.tdx.fd`, not `OVMF.fd`: only `OVMF.tdx.fd` lets the FDE agent read the enrolled KBS URL inside the TD.

```bash
scp <admin>@<tdx-host>:/usr/share/ovmf/OVMF.tdx.fd ~/td-build/
export OVMF=~/td-build/OVMF.tdx.fd
```

## 3. Remove the host's ways in

In `~/td-build`:

```bash
cd ~/td-build
sudo "$TDX_DOCS/harden-image.sh" "$FDE_DIR/canonical-tdx/guest-tools/image/tdx-guest-ubuntu-24.04-generic.qcow2" \
  td-hardened.qcow2 ~/.ssh/id_ed25519.pub
```

The script hardens a copy and leaves the base image unchanged:

- `root` gets no password. The image's default user `tdx` is removed. The script fails if any account still has a password.
- Every console login prompt is masked, and so are systemd's debug shell and the QEMU guest agent.
- cloud-init is off. Otherwise the host could attach a seed disk that adds a password or a key.
- SSH accepts only your public key, only for `root`. The TD gets fresh SSH host keys.
- The initramfs powers off instead of opening a shell when it fails. This hook is in the initrd, which attestation measures.
- The `qemu_fw_cfg` module is blocked, because fw_cfg is an unmeasured host input.
- The node's ports are closed to the host network. On the TD's network card, only SSH (22), HTTP (80), HTTPS (443), DHCP and ICMP come in. The rule finds the card by its name, `enp*`: the name of QEMU's virtio network card in the boot command of step 5. If you change the network card, check the name.

It prints a check of the result and writes the TD's SSH host key to `td-hardened.qcow2.ssh_host_ed25519_key.pub`. Copy that file to your workstation: you pin it in [step 7](#7-boot-again-log-in-and-encrypt-the-data-disk).

`td-hardened.qcow2` isn't encrypted, and it holds the TD's SSH host private keys. The script makes it readable by root only. Delete it after step 4.

## 4. Encrypt the image and store its key

```bash
sudo -E "$TDX_DOCS/make-encrypted-image.sh" td-hardened.qcow2 td-encrypted
```

The script refuses to run while other users can read the key in `/proc` ([Before you start](#before-you-start)). On a host with no other users and no untrusted processes, add `SINGLE_USER_HOST=1`. It takes about 5 minutes. The script:

1. makes a 512-bit disk key and a key id `agtlk/fde/root-<16 hex digits>`, kept in `td-encrypted.secret/`
2. runs FDE's `fde-encrypt_image.sh` with a 30 GB root partition (`ROOT_SIZE=…GB` changes it). FDE opens `td-hardened.qcow2` read-write while it runs: it is a working copy.
3. uploads `RESOURCE_POLICY` to the disk-key Trustee, then stores the key there, with `kbs-client`. It accepts only an `https://` KBS URL.
4. writes `td-encrypted/` for the TDX host: `OVMF_FDE.fd`, `vmlinuz`, `initrd.img`, `td-fde.qcow2`, `td_boot_params.sh`, `key_id`, `SHA256SUMS`. `td-fde.qcow2` takes about the root size on disk, because the integrity format writes every sector.

It prints the key id and the `rtmr_2` value that this build's initrd gives. The key is never printed.

**The firmware to boot is `td-encrypted/OVMF_FDE.fd`**, not the host's `/usr/share/ovmf/OVMF.tdx.fd`. FDE enrols the KBS URL and the key id into that new file. The firmware file you gave in `OVMF` isn't changed. `td_boot_params.sh` points to `OVMF_FDE.fd`.

> [!IMPORTANT]
> `td-encrypted.secret/` holds the only copy of the disk key outside Trustee. Back it up offline, and never copy it to the TDX host. If Trustee loses the key and the backup is gone, the TD's disks can't be opened again.

Then delete the plain hardened image: `sudo rm td-hardened.qcow2`. Keep its `.ssh_host_ed25519_key.pub`.

FDE's own `fde-kbs-store-key` isn't used because it speaks the admin API of Trustee v0.15.

## 5. Copy to the TDX host and boot

**Turn on the AS debug log before the first boot**, on the Trustee host. The AS then logs the measurements of each TD that attests:

```bash
sudo -E AS_LOG=debug "$TDX_DOCS/setup-disk-trustee.sh" <trustee-host-or-ip>
```

Copy `td-encrypted/` (not `td-encrypted.secret/`) to the TDX host and check it:

```bash
cd td-encrypted && sha256sum -c SHA256SUMS
truncate -s 400G td-data.img     # the data disk: a sparse file, encrypted by the TD itself in step 7
```

The data disk needs its full size free on the host: the integrity format in step 7 writes every sector.

The boot is FDE's `boot_td.sh` with these changes:

| Change | Why |
|---|---|
| `panic=-1` on the kernel command line | A failure in the initramfs stops the TD at once instead of opening a shell on the serial console, which the host holds. A safeguard only: in direct boot the firmware doesn't measure the command line ([the known gap](#the-known-gap)), so a host can remove it. The measured layer is the initramfs hook from step 3. |
| `-no-reboot` | A refused boot stops the TD instead of looping |
| No `vhost-vsock-pci` device | No extra channel into the TD. The quote service is reached by QEMU on the host side, which the TD doesn't see. |
| The data disk with serial `stackdata` | `encrypt-data-disk.sh` finds it by that serial |
| libvirt's `virbr0` network instead of QEMU user networking | The TD gets an address that you reach with `ssh -J` through the host. Nothing else forwards to it. |
| Sizes, process name, serial console to a log file, runs in the background | Operations |

Save this as `boot-td.sh` in `td-encrypted/`, make it executable (`chmod +x boot-td.sh`) and run `sudo ./boot-td.sh`. It boots the files of its own folder, `OVMF_FDE.fd` included:

```bash
#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
. ./td_boot_params.sh
NAME=td-agtlk MEM=256G SMP=64 MAC=52:54:00:7d:00:c1   # pick a MAC that no other VM on the host uses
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

Size the TD as in [Intel® TDX](intel-tdx.md). Tested: 64 vCPUs and 256 GB of memory. Then keep the command fixed: `rtmr_0` covers the TD's virtual hardware, so changing the memory, the vCPU count, the disks or the network card changes the measurements and needs a new approval (step 6). The kernel command line isn't measured in this direct boot.

To stop the TD, power it off from inside: `poweroff` over the `ssh -J` session of [step 7](#7-boot-again-log-in-and-encrypt-the-data-disk). `sudo kill "$(sudo cat td-agtlk.pid)"` stops it at once, like pulling the plug: the next boot then replays the file system journals, and in testing `/boot` didn't mount after it, which stops the install's attestation check (it reads the kernel configuration in `/boot`).

## 6. Approve the image's measurements

The first boot is refused: Trustee doesn't know the image yet. The serial log `td-agtlk-serial.log` (readable by root: QEMU runs as root) shows the refusal (`PolicyDeny`), and the TD stops. Read the TD's values from the AS log and approve them:

1. **Read the values** on the Trustee host. The AS logs one `claims = {…}` line per attestation, as JSON. This prints the fields you need from the latest one:

   ```bash
   sudo podman logs disk-trustee-as 2>&1 | grep -F 'claims = {' | tail -1 > td-claims.log
   python3 - td-claims.log <<'EOF'
   import json, sys
   line = open(sys.argv[1]).read()
   claims = json.loads(line.split("claims = ", 1)[1].split(", initdata claims = ", 1)[0])
   body = claims["quote"]["body"]
   for k in ("mr_seam", "mr_td", "rtmr_0", "rtmr_1", "rtmr_2", "xfam", "td_attributes", "mr_config_id"):
       print(f'"{k}": "{body[k]}",')
   EOF
   ```

   With Docker, use `sudo docker logs`. Check the boot time against the log line's timestamp, allowing for a clock difference between the two hosts, so that you approve your TD and not another one.

   Copy the printed lines to the preparation host: the next steps edit your policy file and `refvals.json` there, in `~/td-build`, and upload them with `kbs`. Keep `rtmr_1` and `rtmr_2` for the platform's Trustee too ([step 8](#8-install-the-agent-toolkit)). They are measurements, not secrets.
2. **Check `rtmr_2` against the build.** It must equal the value that `make-encrypted-image.sh` printed, also kept in `td-encrypted.secret/rtmr_2.expected` on the preparation host (readable by root only: `sudo cat td-encrypted.secret/rtmr_2.expected`). If it differs, the host didn't boot your initrd: don't approve. The other values are taken as the host presented them ([What you trust](#what-you-trust)).
3. **Bind the key** in your copy of `fde-resource-policy.rego`:
   - in `fde_bindings`, replace `root-0123456789abcdef` with your key id's last part (the script printed it)
   - put `mr_seam`, `mr_td`, `rtmr_0`, `rtmr_1` and `rtmr_2` into the `fde_td_1` block
   - upload it again: `kbs set-resource-policy --policy-file fde-resource-policy.rego`
4. **Approve the TD in the reference values**, so that the attestation policy grades it as approved. Write all eight values into `refvals.json`, each as a list with one entry per approved TD:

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
   kbs set-reference-value --type sample --provenance-file refvals.json
   ```

   The upload replaces the whole set: keep the values of your other TDs in the file. With several TDs in the lists, a mix of their values also passes the attestation policy. The disk keys stay safe, because each is bound to one TD's exact values in the resource policy.
5. **Turn the AS debug log off again:** `sudo -E "$TDX_DOCS/setup-disk-trustee.sh" <trustee-host-or-ip>`.

Approve again whenever the measurements change:

- a new image: new key id, so add a row to `fde_bindings`, and add its `rtmr_1` and `rtmr_2` to the platform's Trustee ([step 8](#8-install-the-agent-toolkit))
- a changed boot command
- a new firmware
- a TDX module update (`mr_seam`)

## 7. Boot again, log in, and encrypt the data disk

Boot the TD again (`sudo ./boot-td.sh`). The serial log shows `Successfully retrieved k_rfs from Trustee KBS` and `LUKS device opened successfully`. Find the TD's address on the TDX host:

```bash
sudo virsh net-dhcp-leases default      # your MAC, hostname tdx-guest (the initramfs takes a lease of its own first)
```

On your workstation, pin the TD's host key from step 3 and log in through the host:

```bash
echo "agtlk-td $(cut -d' ' -f1,2 td-hardened.qcow2.ssh_host_ed25519_key.pub)" >> ~/.ssh/known_hosts_agtlk_td
ssh -J <admin>@<tdx-host> -o HostKeyAlias=agtlk-td -o UserKnownHostsFile=~/.ssh/known_hosts_agtlk_td \
  root@<td-address>
```

`ssh -J` connects to the TD through the host: the session is end-to-end encrypted between your workstation and the TD, and your key never touches the host. Pinning the host key means a host that answers in the TD's place is refused.

Before you install Kubernetes, copy [`encrypt-data-disk.sh`](intel-tdx/encrypt-data-disk.sh) into the TD. Get it from this repository on your workstation, and copy it the same way you log in:

```bash
scp -J <admin>@<tdx-host> -o HostKeyAlias=agtlk-td -o UserKnownHostsFile=~/.ssh/known_hosts_agtlk_td \
  agent-toolkit/docs/deployment/intel-tdx/encrypt-data-disk.sh root@<td-address>:
```

Then run it inside the TD:

```bash
bash encrypt-data-disk.sh          # checks, and shows what it would do; writes nothing
bash encrypt-data-disk.sh --yes    # about 18 minutes for 400 GB
```

It formats the data disk as LUKS2 with integrity (`aes-xts-plain64` + `hmac-sha256`, 4096-byte sectors). The key is 64 random bytes in `/etc/luks/stackdata.key`, on the encrypted root disk. The script mounts the disk on `/data` and bind-mounts the folders of containerd, the kubelet, etcd and the local-path volumes onto it. It moves no data: it stops if one of these folders already holds data, or if containerd, the kubelet or etcd runs. Running it again with `--yes` only opens and mounts the disk. If the format was interrupted, the disk is LUKS but unusable, and the script stops: run `wipefs -a /dev/disk/by-id/virtio-stackdata` (it erases the disk), then run the script again.

containerd, the kubelet and etcd start only when these folders are mounted. If the data disk doesn't open at a later boot, they don't start on empty folders of the root disk. The rest of the boot goes on, so SSH stays reachable (by design: the data disk's mounts are `nofail`; a boot without the data disk wasn't tested); bring the data disk back, then reboot.

## 8. Install the Agent Toolkit

Install the platform and the Agent Toolkit inside the TD as in [Intel® TDX](intel-tdx.md), working over the `ssh -J` session. The install's attestation still goes to the platform's Trustee (`kbs_address`). The disk-key Trustee is used only at boot.

**First approve the encrypted TD in the platform's Trustee.** That Trustee checks `RTMR1` and `RTMR2` against the reference values of the basic TD. The encrypted TD boots FDE's kernel and initrd directly, so its values differ, and the install's attestation would fail. On the platform's Trustee host:

1. Add this image's `rtmr_1` and `rtmr_2`, printed in [step 6](#6-approve-the-images-measurements), to `kbs/data/reference-values/reference_value/rtmr_1` and `rtmr_2`, as additional entries in `value`, unless a value is there already (in testing, two encrypted images on the same firmware had the same `rtmr_1`). Keep the values that are there, the basic TD's:

   ```json
   "value": ["<rtmr_1 of the basic TD>", "<rtmr_1 of the encrypted TD>"]
   ```

2. Restart RVPS: `docker compose restart rvps` ([Create the reference values](https://github.com/intel/toolkit-manager/blob/main/docs/configuration/tdx-attestation.md#create-the-reference-values)).

Repeat this for every new image.

## Operate the TD without host logins

- **Log in:** only with your key, through the host (`ssh -J`, step 7). There is no console login and no password: if SSH breaks inside the TD, the way back is a new image.
- **Users** sign in to the Agent Toolkit as usual (Keycloak). The TD is on the host's private `virbr0` network: reach its gateway through the host, for example with an SSH tunnel or a host port forward to the TD's port 443. TLS ends inside the TD.
- **Restart** (also after a host reboot): run `boot-td.sh` again. The TD attests again and opens both disks without any input. The disk-key Trustee must be reachable at every boot.
- **Expiries.** Put these dates in a calendar: when one passes, the TD no longer boots.
  - **the approved values:** RVPS keeps values uploaded with `--type sample` for 12 months, then drops them, and every boot is refused (`PolicyDeny`). Upload `refvals.json` again before then (step 6, `kbs set-reference-value`)
  - **the KBS certificate** and **the AS signing certificate** are valid for 1 year. With an expired KBS certificate, the FDE agent refuses the TLS connection; with an expired AS certificate, the KBS refuses the attestation result. Either way the TD gets no key, and the boot stops. Renew them before then: delete `keys/kbs.crt` and `keys/kbs.key`, or `keys/token.key`, and run `setup-disk-trustee.sh` again
  - the images pin the CA, valid for 10 years, so they keep working with a renewed KBS certificate
- **Trustee's admin token:**
  - the admin token is valid for 1 year; to renew it, delete `keys/admin-token` and run `setup-disk-trustee.sh` again
  - to revoke the admin token (for example if a copy leaked), delete `keys/admin.key` and `keys/admin.pub` too, then run the script again: it makes a new admin key and token, and the KBS refuses tokens signed with the old key. Deleting only the token file revokes nothing: the old token stays valid until it expires
- **Updates:** packages inside the TD update as usual. The kernel and initrd don't: the TD always boots the `vmlinuz` and `initrd.img` from the build. For a new kernel, build, approve and move to a new image.
- **Losing the root disk loses the data disk:** its key lives on the root disk. Back up the data you need from inside the TD.
- **Undo the network rule** (inside the TD) if you need other ports from the host network: `systemctl disable --now agtlk-td-input.service`.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Every boot is refused (`PolicyDeny`) | The values aren't approved, or the boot command changed since the approval. Repeat step 6. |
| Refused although the values are approved | Read the AS debug log (step 5). Often Intel reports the platform's TCB as not `UpToDate` (see the commented rule in `fde-attestation-policy.rego`), or the collateral expired. |
| The serial log shows `Failed to read KBS URL: VarNotFound` | The image was enrolled into `OVMF.fd`. Use `OVMF.tdx.fd` (step 2) and repeat step 4. |
| `make-encrypted-image.sh` stops at the `/proc` check | Hide other users' processes, or set `SINGLE_USER_HOST=1` on a host with no other users ([Before you start](#before-you-start)). |
| `fde-encrypt_image.sh` fails on the partition size | Give sizes as `30GB`, not `30G`. |
| `virt-customize` fails, or hangs in its network setup | libguestfs uses `passt` if it's installed. Remove `passt` from the preparation host. |
| `virt-customize` fails with `supermin exited with error status 1` | Run the scripts as root. |
| `encrypt-data-disk.sh` stops: a folder holds data, or a service runs | Run it right after the first login, before you install Kubernetes. |
| `ssh -J` reports a changed host key | Something other than your TD answered, or the image was rebuilt. Don't accept the key: check the TD and the pinned key. |

## Tested with

| Piece | Version |
|---|---|
| TDX host | Ubuntu 24.04, Canonical's TDX stack: kernel `6.8.0-1028-intel`, QEMU 8.2.2, `ovmf 2024.02-3+tdx1.0` (`OVMF.tdx.fd`), host quote service on vsock 4050 |
| TD image | Canonical's Ubuntu 24.04 TD image (tag `3.3`, from the FDE tool) |
| Intel FDE tool | [`intel/confidential-computing.tee.tools`](https://github.com/intel/confidential-computing.tee.tools) at `2a59d82` |
| Disk-key Trustee | v0.23.0 release images (digests in `setup-disk-trustee.sh`) under Podman 4.9.3, `kbs-client` v0.23.0 (`564a3ba`), Intel PCS as the collateral service |
| Platform's Trustee | as in Toolkit Manager's guide (commit `8b0f078`, after v0.23.0) |
| TD | 64 vCPUs, 256 GB memory, 30 GB root, 400 GB data disk |
| Platform TCB | `OutOfDate` with Intel: the disk-key Trustee ran with its attestation policy's `OutOfDate` rule on ([step 1](#upload-the-policies-before-any-key-is-stored)) |

All steps of this chapter ran end to end with the helpers as published here, on the setup above: the disk-key Trustee from `setup-disk-trustee.sh`, the uploads of `make-encrypted-image.sh`, the refused first boot and the approval with the step 6 parser, `encrypt-data-disk.sh` with its refusals and its `RequiresMountsFor=` drop-ins, the Agent Toolkit install with the checks of [Intel® TDX](intel-tdx.md#3-check-the-install), and restarts of the TD.

---

*Intel, the Intel logo, and other Intel marks are trademarks of Intel Corporation or its subsidiaries.*
