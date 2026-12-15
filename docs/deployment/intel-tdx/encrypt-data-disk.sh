#!/bin/bash
# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Inside the encrypted TD, as root, once, on its first boot and before Kubernetes is installed: the TD encrypts
# its own data disk (the second virtio disk, serial "stackdata") and puts the cluster's data folders on it.
# It moves no data: it stops if a folder already holds data or if containerd, the kubelet or etcd runs.
#   - LUKS2 with integrity (aes-xts-plain64 + hmac-sha256, 4096-byte sectors, like the FDE root disk): the host can
#     neither read nor silently change sectors (a changed sector gives an I/O error, not wrong data)
#   - the key: 64 random bytes made here, in /etc/luks/stackdata.key (root only), on the encrypted root disk.
#     The root disk opens only after attestation (but see "The known gap" in intel-tdx-encrypted-disks.md)
#   - a crypttab entry (not in the initramfs: the TD boots the measured initramfs built by FDE; root doesn't need
#     this disk)
#   - /data, with bind mounts for containerd, kubelet, etcd and the local-path volumes ("nofail": the boot goes
#     on and SSH stays reachable), and containerd, the kubelet and etcd get RequiresMountsFor= drop-ins: if the
#     data disk doesn't open, they don't start on empty folders of the root disk (etcd would start with an
#     empty database). Bring the data disk back, then reboot or start the mounts and services
# The integrity format writes every sector once: about 18 minutes for 400 GB.
# Usage: encrypt-data-disk.sh [--yes]   (without --yes it only checks and prints what it would do: no writes)
#   DEV=<device> overrides the data disk (default /dev/disk/by-id/virtio-stackdata)
# Running it again with --yes only opens and mounts the disk. If an earlier luksFormat didn't finish (no
# /etc/luks/stackdata.formatted), it stops: wipe the disk's header (wipefs -a <device>), then run it again.
set -euo pipefail

case "${1:-}" in
  -h|--help) sed -n '5,22s/^# \{0,1\}//p' "$0"; exit 0;;
  ""|--yes) ;;
  *) echo "usage: $0 [--yes]" >&2; exit 2;;
esac
DEV=${DEV:-/dev/disk/by-id/virtio-stackdata}; NAME=stackdata; KEY=/etc/luks/stackdata.key
DONE=/etc/luks/stackdata.formatted   # written only after luksFormat (with its integrity wipe) has finished
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

echo "== TD check"
[ -c /dev/tdx_guest ] || { echo "no /dev/tdx_guest: not an Intel TDX TD" >&2; exit 1; }
[ "$(lsblk -no TYPE "$(findmnt -no SOURCE /)" 2>/dev/null | head -1)" = crypt ] || { echo "root is not on an encrypted (dm-crypt) device: stop" >&2; exit 1; }
[ -e "$DEV" ] || { echo "data disk not found: $DEV" >&2; lsblk >&2; exit 1; }
DIRS="/var/lib/containerd /var/lib/kubelet /var/lib/etcd /opt/local-path-provisioner"
UNITS="containerd.service kubelet.service etcd.service"
pending=
for d in $DIRS; do
  mountpoint -q "$d" && continue
  pending=1
  if [ -d "$d" ] && [ -n "$(ls -A "$d")" ]; then
    echo "$d already holds data and is not on the data disk: run this before Kubernetes is installed" >&2; exit 1
  fi
done
if [ -n "$pending" ]; then
  for u in $UNITS; do
    if systemctl is-active --quiet "$u"; then echo "$u is running: run this before Kubernetes is installed" >&2; exit 1; fi
  done
fi

if cryptsetup isLuks "$DEV" 2>/dev/null; then
  [ -s "$KEY" ] && [ -e "$DONE" ] || {
    echo "$DEV is LUKS, but $KEY or $DONE is missing: an earlier luksFormat didn't finish, or the disk belongs" >&2
    echo "to another root disk. Don't use it. To start over (erases the disk): wipefs -a $DEV, then run again" >&2
    exit 1; }
  [ "${1:-}" = "--yes" ] || { echo "already LUKS: would open and mount it; run with --yes"; exit 0; }
  echo "already LUKS: only opening + mounting"
else
  if blkid "$DEV" >/dev/null 2>&1; then
    echo "the disk has data on it ($(blkid -o export "$DEV" | tr '\n' ' ')): stop" >&2; exit 1
  fi
  [ "${1:-}" = "--yes" ] || { echo "would format $DEV ($(lsblk -dno SIZE "$DEV")) as LUKS2 + integrity; run with --yes"; exit 0; }
  install -d -m 700 /etc/luks
  [ -s "$KEY" ] || (umask 277; head -c 64 /dev/urandom > "$KEY")
  echo "== luksFormat (integrity: writes the whole disk) $(date -u +%T)"
  cryptsetup luksFormat -q --type luks2 --cipher aes-xts-plain64 --key-size 512 --integrity hmac-sha256 --sector-size 4096 \
     --pbkdf pbkdf2 --key-file "$KEY" --label stackdata-luks "$DEV"
  date -u +%FT%TZ > "$DONE"
  echo "== done $(date -u +%T)"
fi
[ -e /dev/mapper/$NAME ] || cryptsetup open --key-file "$KEY" "$DEV" $NAME
grep -q "^$NAME " /etc/crypttab 2>/dev/null || echo "$NAME $DEV $KEY luks,nofail" >> /etc/crypttab
blkid /dev/mapper/$NAME >/dev/null 2>&1 || mkfs.ext4 -q -L stackdata /dev/mapper/$NAME
mkdir -p /data
grep -q "^/dev/mapper/$NAME " /etc/fstab || echo "/dev/mapper/$NAME /data ext4 defaults,nofail,x-systemd.requires=systemd-cryptsetup@$NAME.service 0 2" >> /etc/fstab
systemctl daemon-reload
mountpoint -q /data || mount /data
for d in $DIRS; do
  t=/data/$(echo "${d#/}" | tr / _)
  mkdir -p "$t" "$d"
  grep -q " $d none bind" /etc/fstab || echo "$t $d none bind,nofail,x-systemd.requires=/data 0 0" >> /etc/fstab
  mountpoint -q "$d" || mount "$d"
done
# containerd, the kubelet and etcd start only when the data folders are mounted (the units may not exist yet)
for u in $UNITS; do
  install -d -m 755 "/etc/systemd/system/$u.d"
  printf '[Unit]\nRequiresMountsFor=%s\n' "$DIRS" > "/etc/systemd/system/$u.d/10-stackdata.conf"
done
systemctl daemon-reload

echo "== result"
cryptsetup status $NAME | grep -E "type|cipher|integrity|device:"
findmnt -no TARGET,SOURCE,SIZE /data
for d in $DIRS; do findmnt -no TARGET,SOURCE "$d"; done
ls -l "$KEY"
df -h / /data | tail -2
