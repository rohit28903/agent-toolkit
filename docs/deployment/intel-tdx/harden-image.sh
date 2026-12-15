#!/bin/bash
# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Remove the host's ways into a TD image, before the image is encrypted.
# Run on the trusted preparation host, as root, on a COPY of the base image built by Intel's FDE recipe
# (Canonical's Ubuntu 24.04 TD image). The input image is not changed.
#
# What it does inside the copy:
#   - no passwords: root gets "*" (no password matches); the image's default user "tdx" and its sudo rule are removed
#   - SSH: public key only, root only, with your key; fresh SSH host keys (so you can pin the TD's key)
#   - no login prompt on any console: every getty is masked (the host holds the serial console)
#   - cloud-init off: otherwise the host could attach a seed disk at boot that adds a password or a key
#   - the start-up ramdisk powers off instead of opening a shell when it fails. This hook is in the initrd, which
#     attestation measures; "panic=-1" on the kernel command line is not measured with Canonical's OVMF.tdx.fd
#   - no qemu_fw_cfg module: fw_cfg is an unmeasured host input
#   - an nftables table that closes the node's ports to the host network: on the TD's network card only
#     SSH 22, HTTP 80, HTTPS 443, DHCP and ICMP come in (pod and cluster traffic is not affected). The card is
#     matched by its name, enp* (virtio-net on QEMU's q35 machine): edit td-input.nft below for another name
#
# Usage: harden-image.sh <base.qcow2> <hardened.qcow2> <ssh-public-key-file>
# Writes <hardened.qcow2>.ssh_host_ed25519_key.pub: the TD's SSH host key, for your known_hosts.
# <hardened.qcow2> is not encrypted and holds the TD's SSH host private keys: it is made readable by root only.
# Delete it once the encrypted image is made.
# Needs: libguestfs-tools (virt-customize, virt-cat, virt-ls), ssh-keygen.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: harden-image.sh <base.qcow2> <hardened.qcow2> <ssh-public-key-file>
  Run as root on the trusted preparation host. Copies <base.qcow2> to <hardened.qcow2> and hardens the copy:
  no passwords, no consoles, no cloud-init, key-only SSH for root with <ssh-public-key-file>, fresh host keys.
  Writes <hardened.qcow2>.ssh_host_ed25519_key.pub (the TD's SSH host key, for your known_hosts).
USAGE
}
case "${1:-}" in -h|--help) usage; exit 0;; esac
[ $# -eq 3 ] || { usage >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "run as root (libguestfs needs the host kernel, readable by root only)" >&2; exit 1; }
IN=$1; OUT=$2; PUB=$3
[ -f "$IN" ] || { echo "base image not found: $IN" >&2; exit 1; }
[ -s "$PUB" ] || { echo "SSH public key file not found or empty: $PUB" >&2; exit 1; }
if grep -q PRIVATE "$PUB"; then echo "$PUB holds a PRIVATE key: give the .pub file" >&2; exit 1; fi
[ "$(readlink -f "$IN")" != "$(readlink -f "$OUT")" ] || { echo "the output must be a copy, not the base image" >&2; exit 1; }
[ ! -e "$OUT" ] || { echo "$OUT exists: remove it first, or give another name" >&2; exit 1; }
for t in virt-customize virt-cat virt-ls ssh-keygen; do
  command -v "$t" >/dev/null || { echo "missing: $t (apt install libguestfs-tools openssh-client)" >&2; exit 1; }
done

# the copy holds the SSH host private keys and no disk encryption yet: root only
(umask 077; cp --sparse=always "$IN" "$OUT"); chmod 600 "$OUT"

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

# sshd takes the first value it reads: the 00- prefix wins over later drop-ins.
cat > "$T/sshd.conf" <<'CONF'
# Key-only SSH, root only (harden-image.sh).
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin prohibit-password
AuthenticationMethods publickey
AllowUsers root
AuthorizedKeysFile .ssh/authorized_keys
X11Forwarding no
CONF

# initramfs-tools runs /scripts/panic before it opens a shell on the console. Power off instead.
cat > "$T/panic-poweroff" <<'HOOK'
#!/bin/sh
# harden-image.sh: no shell on the console when the start-up ramdisk fails.
case $1 in prereqs) exit 0;; esac
echo "start-up failed; powering off (no shell)"
poweroff -f
HOOK

# The node's own ports are closed to the host network (the host is on the TD's network). One separate table,
# input hook only, only for packets that arrive on the TD's network card (iifname enp*): kube-proxy's and the
# CNI's tables are never flushed or touched, and forwarded traffic (the gateway's LoadBalancer) is not affected.
cat > "$T/td-input.nft" <<'NFT'
# harden-image.sh: only the TD's own network card
table inet agtlk_td_input
delete table inet agtlk_td_input
table inet agtlk_td_input {
	chain input {
		type filter hook input priority -10; policy accept;
		iifname != "enp*" accept
		ct state established,related accept
		ct state invalid drop
		tcp dport { 22, 80, 443 } accept
		udp dport 68 accept
		meta l4proto { icmp, ipv6-icmp } accept
		counter drop
	}
}
NFT

# Ubuntu's nftables.service is not used: its default config starts with "flush ruleset", which would wipe
# kube-proxy's and the CNI's rules.
cat > "$T/agtlk-td-input.service" <<'UNIT'
[Unit]
Description=Close the TD's node ports to the host network
DefaultDependencies=no
Before=network-pre.target kubelet.service
Wants=network-pre.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/agtlk/td-input.nft
ExecStop=/usr/sbin/nft delete table inet agtlk_td_input

[Install]
WantedBy=multi-user.target
UNIT

printf '%s\n' '# harden-image.sh: no fw_cfg in the TD (an unmeasured host input)' \
  'blacklist qemu_fw_cfg' 'install qemu_fw_cfg /bin/false' > "$T/no-fw-cfg.conf"

echo "== hardening $OUT"
# The commands run inside the image: $u is expanded there, not here.
# shellcheck disable=SC2016
virt-customize -q -a "$OUT" \
  --run-command 'test -x /usr/sbin/nft || { echo "nft not in the image (install nftables in it)" >&2; exit 1; }' \
  --run-command 'usermod -p "*" root && (userdel -r tdx 2>/dev/null || true) && rm -f /etc/sudoers.d/90-cloud-init-users && (groupdel lxd 2>/dev/null || true)' \
  --ssh-inject "root:file:$PUB" \
  --upload "$T/sshd.conf:/etc/ssh/sshd_config.d/00-hardening.conf" \
  --run-command 'chown root:root /etc/ssh/sshd_config.d/00-hardening.conf && chmod 644 /etc/ssh/sshd_config.d/00-hardening.conf' \
  --mkdir /etc/initramfs-tools/scripts/panic \
  --upload "$T/panic-poweroff:/etc/initramfs-tools/scripts/panic/00-poweroff" \
  --run-command 'chown root:root /etc/initramfs-tools/scripts/panic/00-poweroff && chmod 755 /etc/initramfs-tools/scripts/panic/00-poweroff' \
  --run-command 'rm -f /etc/ssh/ssh_host_* && ssh-keygen -A' \
  --run-command 'systemctl disable ssh.socket && systemctl enable ssh.service' \
  --run-command 'for u in serial-getty@.service getty@.service console-getty.service container-getty@.service; do ln -sf /dev/null /etc/systemd/system/$u; done' \
  --run-command 'ln -sf /dev/null /etc/systemd/system/debug-shell.service && ln -sf /dev/null /etc/systemd/system/qemu-guest-agent.service' \
  --upload "$T/no-fw-cfg.conf:/etc/modprobe.d/no-fw-cfg.conf" \
  --mkdir /etc/agtlk \
  --upload "$T/td-input.nft:/etc/agtlk/td-input.nft" \
  --upload "$T/agtlk-td-input.service:/etc/systemd/system/agtlk-td-input.service" \
  --run-command 'chown -R root:root /etc/agtlk /etc/modprobe.d/no-fw-cfg.conf /etc/systemd/system/agtlk-td-input.service && chmod 755 /etc/agtlk && chmod 644 /etc/agtlk/td-input.nft /etc/modprobe.d/no-fw-cfg.conf /etc/systemd/system/agtlk-td-input.service && systemctl enable agtlk-td-input.service' \
  --touch /etc/cloud/cloud-init.disabled \
  --run-command 'systemctl mask cloud-init-local.service cloud-init.service cloud-config.service cloud-final.service'

virt-cat -a "$OUT" /etc/ssh/ssh_host_ed25519_key.pub > "$OUT.ssh_host_ed25519_key.pub"

echo "== check (inside the image)"
# fails if any account still has a password (or an empty one), or if the user tdx is still there
virt-cat -a "$OUT" /etc/shadow | awk -F: '
  $1=="root"||$1=="tdx" {print $1, "password field:", ($2 ~ /^\$/ ? "HAS-PASSWORD" : ($2 == "" ? "EMPTY" : $2))}
  $2 ~ /^\$/ {print "account with a password: " $1 > "/dev/stderr"; bad=1}
  $2 == "" {print "account with an empty password: " $1 > "/dev/stderr"; bad=1}
  $1=="tdx" {print "the user tdx is still there" > "/dev/stderr"; bad=1}
  END {exit bad}' || { echo "check failed: $OUT is not hardened; delete it" >&2; exit 1; }
echo "sudoers.d: $(virt-ls -a "$OUT" /etc/sudoers.d/ | tr '\n' ' ')"
virt-ls -l -a "$OUT" /etc/systemd/system/ | awk '$1 ~ /^l/ && /getty|cloud-|debug-shell|guest-agent/{print $NF, $(NF-2)}'
virt-cat -a "$OUT" /root/.ssh/authorized_keys | awk '{print "authorized key:", $1, $3}'
echo "TD host key: $(ssh-keygen -lf "$OUT.ssh_host_ed25519_key.pub")"
echo "host key file for your known_hosts: $OUT.ssh_host_ed25519_key.pub"
