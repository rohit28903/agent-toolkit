#!/bin/bash
# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Encrypt a hardened TD image with Intel's FDE tool and store its disk key in Trustee.
# Run on the trusted preparation host, as root (the disk key is made here).
#   1. a new root-disk key (512 bit, hex) and key id agtlk/fde/root-<16 hex digits>, kept in SECRET_DIR (0700)
#   2. Intel FDE's fde-encrypt_image.sh: LUKS2 root disk, the FDE agent in the initramfs, the KBS URL and the
#      key id enrolled into the firmware, the KBS certificate pinned in the image
#   3. the key into Trustee with kbs-client (FDE's own fde-kbs-store-key speaks the admin API of Trustee v0.15),
#      right after uploading the binding resource policy RESOURCE_POLICY (your copy of fde-resource-policy.rego):
#      Trustee's default resource policy releases every resource to any TEE, so the key is never stored without it
#   4. the raw image converted to qcow2 (about ROOT_SIZE on disk: the integrity format writes every sector);
#      td_boot_params.sh and SHA256SUMS written for the TDX host
# The key is never printed or logged. FDE takes it only as a command-line argument, and /proc/<pid>/cmdline is
# readable by every user on this host while step 2 runs. So the script runs only if /proc hides other users'
# processes (mount -o remount,hidepid=invisible /proc) or if you confirm SINGLE_USER_HOST=1: no other user and no
# untrusted process on this host.
# FDE mounts <hardened.qcow2> read-write while it runs: it is a working copy. Needs about 2 x ROOT_SIZE free.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: make-encrypted-image.sh <hardened.qcow2> <out-dir>
  Run as root on the trusted preparation host. Environment:
    FDE_DIR          the full-disk-encryption folder of Intel's FDE tool, binaries built (required)
    OVMF             the firmware the TD boots with on the TDX host, e.g. a copy of its
                     /usr/share/ovmf/OVMF.tdx.fd; the KBS URL and key id are enrolled into a copy (required)
    KBS_URL          the Trustee KBS URL the TD reaches at boot, https://<host>:<port> (required)
    KBS_CERT         the CA certificate of that KBS's HTTPS endpoint, PEM (required)
    KBS_ADMIN_TOKEN  the Trustee admin token file (required)
    RESOURCE_POLICY  your copy of fde-resource-policy.rego, with the rows of all your images (required): it is
                     uploaded right before the key is stored, and it replaces the KBS's whole resource policy
    KBS_CLIENT       kbs-client binary of the same Trustee release (default: kbs-client in PATH)
    ROOT_SIZE        root partition size as FDE expects it, e.g. 30GB (not 30G) (default: 30GB)
    SECRET_DIR       where the key and key id are kept (default: <out-dir>.secret); never copy it to the TDX host
    FORCE=1          encrypt again although <out-dir> already holds an image
    SINGLE_USER_HOST=1  no other user or untrusted process on this host (else /proc must have hidepid)
  Re-running with the same SECRET_DIR reuses its key and key id.
  Output in <out-dir>: OVMF_FDE.fd, vmlinuz, initrd.img, td-fde.qcow2, td_boot_params.sh, key_id, SHA256SUMS.
  OVMF_FDE.fd is the firmware with the KBS URL and key id enrolled: the TD boots with it. OVMF is not changed.
USAGE
}
case "${1:-}" in -h|--help) usage; exit 0;; esac
[ $# -eq 2 ] || { usage >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
for v in FDE_DIR OVMF KBS_URL KBS_CERT KBS_ADMIN_TOKEN RESOURCE_POLICY; do
  [ -n "${!v:-}" ] || { echo "set $v (see --help)" >&2; exit 2; }
done
BASE=$(readlink -m "$1"); OUT=$(readlink -m "$2")
# absolute paths: FDE runs in its own folder
FDE_DIR=$(readlink -m "$FDE_DIR"); OVMF=$(readlink -m "$OVMF"); KBS_CERT=$(readlink -m "$KBS_CERT")
KBS_ADMIN_TOKEN=$(readlink -m "$KBS_ADMIN_TOKEN"); RESOURCE_POLICY=$(readlink -m "$RESOURCE_POLICY")
KBS_CLIENT=${KBS_CLIENT:-kbs-client}; ROOT_SIZE=${ROOT_SIZE:-30GB}; SECRET_DIR=$(readlink -m "${SECRET_DIR:-$OUT.secret}")
ENCRYPT=$FDE_DIR/tools/image/fde-encrypt_image.sh; PARAMS=$FDE_DIR/tools/image/td_boot_params.sh

[ -f "$BASE" ] || { echo "image not found: $1" >&2; exit 1; }
[ -x "$ENCRYPT" ] || { echo "not found: $ENCRYPT (FDE_DIR must be the full-disk-encryption folder)" >&2; exit 1; }
for f in "$OVMF" "$KBS_CERT" "$KBS_ADMIN_TOKEN" "$RESOURCE_POLICY"; do [ -s "$f" ] || { echo "not found or empty: $f" >&2; exit 1; }; done
if ! grep -q '^fde_bindings :=' "$RESOURCE_POLICY" || ! grep -q '^default allow := false' "$RESOURCE_POLICY"; then
  echo "RESOURCE_POLICY must be your copy of fde-resource-policy.rego: $RESOURCE_POLICY" >&2; exit 2
fi
command -v "$KBS_CLIENT" >/dev/null || { echo "kbs-client not found: $KBS_CLIENT" >&2; exit 1; }
command -v qemu-img >/dev/null || { echo "qemu-img not found (apt install qemu-utils)" >&2; exit 1; }
command -v openssl >/dev/null || { echo "openssl not found (apt install openssl)" >&2; exit 1; }
case $KBS_URL in https://*) ;; *) echo "KBS_URL must be https:// (the FDE agent pins KBS_CERT)" >&2; exit 2;; esac
[[ $ROOT_SIZE =~ ^[0-9]+(MB|GB)$ ]] || { echo "ROOT_SIZE as FDE expects it, e.g. 30GB (not 30G)" >&2; exit 2; }
case "$SECRET_DIR/" in "$OUT"/*) echo "SECRET_DIR must not be inside <out-dir> (that folder goes to the TDX host)" >&2; exit 2;; esac
if [ -e "$OUT/td-fde.qcow2" ] && [ "${FORCE:-}" != 1 ]; then
  echo "$OUT already holds an encrypted image; FORCE=1 to encrypt again" >&2; exit 1
fi
if ! grep -qE '(^|,)hidepid=(2|invisible)(,|$)' <<<"$(findmnt -no OPTIONS /proc)" && [ "${SINGLE_USER_HOST:-}" != 1 ]; then
  echo "FDE takes the disk key on its command line, which every user here can read in /proc while it runs." >&2
  echo "Hide other users' processes (mount -o remount,hidepid=invisible /proc), or set SINGLE_USER_HOST=1 if no" >&2
  echo "other user and no untrusted process runs on this host." >&2
  exit 1
fi
FDE_REV=$(git -c safe.directory='*' -C "$FDE_DIR" rev-parse --short=7 HEAD 2>/dev/null || echo unknown)
[ "$FDE_REV" = 2a59d82 ] || echo "note: the FDE tool is at $FDE_REV; this script was tested with 2a59d82" >&2

# 1. key and key id (kept; reused when the script runs again with the same SECRET_DIR)
mkdir -p "$OUT"
(umask 077; mkdir -p "$SECRET_DIR"); chmod 700 "$SECRET_DIR"
# 128 hex digits and a newline (the tested format): FDE gets the digits, Trustee stores the file as it is
[ -s "$SECRET_DIR/k_rfs.hex" ] || (umask 077; openssl rand -hex 64 > "$SECRET_DIR/k_rfs.hex")
[ -s "$SECRET_DIR/key_id" ] || echo "agtlk/fde/root-$(openssl rand -hex 8)" > "$SECRET_DIR/key_id"
ID=$(cat "$SECRET_DIR/key_id")
echo "key id: $ID"
echo "firmware to enrol: $OVMF"
echo "KBS: $KBS_URL"

# masks the key in anything this script shows from FDE's log
show_log() {
  local k line; k=$(cat "$SECRET_DIR/k_rfs.hex")
  while IFS= read -r line; do printf '%s\n' "${line//$k/<k_rfs>}"; done
}

# 2. Intel FDE: encrypt (it writes td_boot_params.sh into its own tools/image/ folder, overwritten by every run)
LOG=$SECRET_DIR/encrypt.log
STAMP=$(mktemp); trap 'rm -f "$STAMP"' EXIT
echo "== encrypting (several minutes; log: $LOG)"
rm -f "$OUT/td-fde.img"
if ! (cd "$FDE_DIR" && "$ENCRYPT" -p "$BASE" -e "$OUT/td-fde.img" -f "$OVMF" -k "$(cat "$SECRET_DIR/k_rfs.hex")" \
        -c "$KBS_CERT" -i "$ID" -u "$KBS_URL" -r "$ROOT_SIZE") > "$LOG" 2>&1; then
  echo "fde-encrypt_image.sh failed; last lines of its log:" >&2
  tail -25 "$LOG" | show_log >&2
  exit 1
fi
grep -A8 "Important Boot Related Files" "$LOG" | show_log || true
[ "$PARAMS" -nt "$STAMP" ] || { echo "FDE wrote no new $PARAMS" >&2; exit 1; }

# td_boot_params.sh for the TDX host: the same values as FDE's, with paths relative to its own folder
UUID_PART_ROOTFS=; LABEL_DEV_ROOTFS_DEC=; OVMF_PATH=; KERNEL_PATH=; INITRD_PATH=
# shellcheck source=/dev/null
. "$PARAMS"
[ -n "$UUID_PART_ROOTFS" ] && [ -n "$LABEL_DEV_ROOTFS_DEC" ] || { echo "incomplete $PARAMS" >&2; exit 1; }
cat > "$OUT/td_boot_params.sh" <<EOF
# Boot parameters of this encrypted TD image (from Intel FDE's td_boot_params.sh). Source it from its folder.
TD_DIR=\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)
UUID_PART_ROOTFS=$UUID_PART_ROOTFS
LABEL_DEV_ROOTFS_DEC=$LABEL_DEV_ROOTFS_DEC
OVMF_PATH=\$TD_DIR/$(basename "$OVMF_PATH")
KERNEL_PATH=\$TD_DIR/$(basename "$KERNEL_PATH")
INITRD_PATH=\$TD_DIR/$(basename "$INITRD_PATH")
TD_IMAGE_PATH=\$TD_DIR/td-fde.qcow2
EOF
echo "$ID" > "$OUT/key_id"

# 3. the binding resource policy, then the key into Trustee (kbs-client prints the stored value: keep its output
#    away). If the policy upload fails, the key isn't stored.
kbs() { "$KBS_CLIENT" --url "$KBS_URL" --cert-file "$KBS_CERT" config --admin-token-file "$KBS_ADMIN_TOKEN" "$@"; }
kbs set-resource-policy --policy-file "$RESOURCE_POLICY" > /dev/null \
  || { echo "uploading RESOURCE_POLICY failed (check KBS_URL, KBS_CERT, KBS_ADMIN_TOKEN, proxy settings): key not stored" >&2; exit 1; }
echo "resource policy uploaded: $RESOURCE_POLICY"
kbs set-resource --path "$ID" --resource-file "$SECRET_DIR/k_rfs.hex" > /dev/null \
  || { echo "storing the key in Trustee failed (check KBS_URL, KBS_CERT, KBS_ADMIN_TOKEN, proxy settings)" >&2; exit 1; }
echo "key stored in Trustee: $ID"

# 4. qcow2 for the copy (not sparse: about ROOT_SIZE, the integrity format wrote every sector); checksums
echo "== converting to qcow2"
qemu-img convert -O qcow2 "$OUT/td-fde.img" "$OUT/td-fde.qcow2"
rm -f "$OUT/td-fde.img"
(cd "$OUT" && sha256sum "$(basename "$OVMF_PATH")" "$(basename "$KERNEL_PATH")" "$(basename "$INITRD_PATH")" \
   td-fde.qcow2 td_boot_params.sh > SHA256SUMS)
ls -l --block-size=M "$OUT"
# With Canonical's OVMF.tdx.fd in direct boot, rtmr_2 measures only the initrd: SHA-384 of (48 zero bytes ||
# SHA-384 of the initrd). Kept here, on the trusted side, to check the value of the first boot against the build.
{ head -c 48 /dev/zero; openssl dgst -sha384 -binary "$OUT/$(basename "$INITRD_PATH")"; } \
  | openssl dgst -sha384 -r | cut -d' ' -f1 > "$SECRET_DIR/rtmr_2.expected"
echo "rtmr_2 expected from this build's initrd: $(cat "$SECRET_DIR/rtmr_2.expected") (also in $SECRET_DIR/rtmr_2.expected)"
echo "done. Copy $OUT to the TDX host (not $SECRET_DIR). Key id for the Trustee policy: ${ID##*/}"
