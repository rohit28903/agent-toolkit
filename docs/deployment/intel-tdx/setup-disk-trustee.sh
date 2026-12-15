#!/bin/bash
# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
#
# Start a separate Trustee for the encrypted TD's disk keys: the KBS, the attestation service (AS) and the
# reference value provider (RVPS), Trustee v0.23.0 release images pinned by digest, the KBS on HTTPS with its own
# CA. Run as root on the Trustee host. It is separate from the platform's evaluation Trustee (plain HTTP, test
# resource only), which stays as it is.
#   1. an admin key and an admin token (a JWT signed with that key, valid 1 year): keys/admin-token
#   2. the key and certificate the AS signs its attestation tokens with (the KBS trusts them)
#   3. a CA (keys/kbs-ca.crt) and the KBS's HTTPS certificate for <kbs-host>, signed by that CA
#   4. the configuration of the three services, then the three containers on their own network
# Keys and certificates are made once and kept; the containers are recreated on every run. Policies, reference
# values and resources are kept in <dir>/data across runs. keys/ itself isn't mounted: each container gets only
# the key files it needs, so the admin key and the two CA keys stay outside the containers.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: setup-disk-trustee.sh <kbs-host>
  <kbs-host>   the IP address or DNS name the TD uses in KBS_URL; the HTTPS certificate is made for it
  Run as root on the Trustee host (sudo -E keeps the proxy settings). Environment:
    TRUSTEE_DIR  keys, configuration and data (default: /opt/disk-trustee)
    KBS_PORT     the KBS's HTTPS port on the host (default: 8443)
    CTR          podman (default, tested) or docker
    AS_LOG       info (default) or debug: debug logs each TD's measurements (needed to approve a new image)
    PCS_URL      the TDX collateral service (default: Intel PCS, https://api.trustedservices.intel.com/sgx/certification/v4/)
    https_proxy  passed to the AS for PCS_URL, if set
  Prints the KBS URL, the CA certificate and the admin token file for kbs-client.
USAGE
}
case "${1:-}" in -h|--help) usage; exit 0;; esac
[ $# -eq 1 ] || { usage >&2; exit 2; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
HOST=$1
DIR=$(readlink -m "${TRUSTEE_DIR:-/opt/disk-trustee}")
PORT=${KBS_PORT:-8443}; CTR=${CTR:-podman}; AS_LOG=${AS_LOG:-info}
PCS_URL=${PCS_URL:-https://api.trustedservices.intel.com/sgx/certification/v4/}
case $AS_LOG in info|debug) ;; *) echo "AS_LOG must be info or debug" >&2; exit 2;; esac
case $CTR in podman|docker) ;; *) echo "CTR must be podman or docker" >&2; exit 2;; esac
[[ $PORT =~ ^[0-9]+$ ]] || { echo "KBS_PORT must be a number" >&2; exit 2; }
for t in "$CTR" openssl curl; do command -v "$t" >/dev/null || { echo "missing: $t" >&2; exit 1; }; done
# the containers find each other by name: podman needs the netavark backend (its DNS, aardvark-dns), not CNI
if [ "$CTR" = podman ]; then
  NB=$(podman info --format '{{.Host.NetworkBackend}}' 2>/dev/null || true)
  [ "$NB" = netavark ] || {
    echo "podman's network backend is '${NB:-unknown}', not netavark: the containers can't find each other by name." >&2
    echo "Set it in /etc/containers/containers.conf.d/ ([network] network_backend = \"netavark\", see containers.conf(5);" >&2
    echo "existing containers and networks must be made again), then run this again." >&2
    exit 1; }
fi

# Trustee v0.23.0 release images
IMG_KBS=ghcr.io/confidential-containers/key-broker-service@sha256:54d1f564452c57e22f3cb3325931601ac8fc8b55d54b671263d0ba1fb0a3b3cd
IMG_AS=ghcr.io/confidential-containers/attestation-service@sha256:3a656ce005fffbe702ab2d857845f46bacda4fa0024d3911dad93b66db864900
IMG_RVPS=ghcr.io/confidential-containers/reference-value-provider-service@sha256:76e6398accf8c696233678c8ac3496b69367081c7574159e97ba7fc82b9d4a21
N=disk-trustee   # prefix of the containers and their network
NP=localhost,127.0.0.1,$N-as,$N-rvps,$N-kbs
if [[ $HOST =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then SAN="IP:$HOST"; CHECK=(-checkip "$HOST"); else SAN="DNS:$HOST"; CHECK=(-checkhost "$HOST"); fi
U=/opt/confidential-containers/kbs/user-keys

umask 077
mkdir -p "$DIR/keys" "$DIR/config" "$DIR/data/as" "$DIR/data/kbs" "$DIR/data/rvps"
chmod 700 "$DIR" "$DIR/keys" "$DIR/data"
cd "$DIR/keys"

# 1. admin key + admin token (JWT, EdDSA; the KBS checks issuer, audience and the key)
if [ ! -s admin.key ] || [ ! -s admin.pub ]; then
  openssl genpkey -algorithm ed25519 -out admin.key
  openssl pkey -in admin.key -pubout -out admin.pub
  rm -f admin-token   # a token signed with an old key: make a new one (the old one is refused from now on)
fi
if [ ! -s admin-token ]; then
  b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
  iat=$(date +%s); exp=$((iat + 31536000))
  h=$(printf '%s' '{"alg":"EdDSA","typ":"JWT"}' | b64url)
  p=$(printf '%s' "{\"iss\":\"disk-trustee\",\"sub\":\"admin\",\"aud\":[\"KBS\"],\"role\":\"admin\",\"iat\":$iat,\"exp\":$exp}" | b64url)
  printf '%s' "$h.$p" > jwt.in
  s=$(openssl pkeyutl -sign -inkey admin.key -rawin -in jwt.in | b64url); rm -f jwt.in
  printf '%s.%s.%s\n' "$h" "$p" "$s" > admin-token
fi
# 2. the AS's token signer (EAR tokens); the KBS trusts this chain
if [ ! -s token.key ]; then
  openssl genrsa -traditional -out token-ca.key 2048 2>/dev/null
  openssl req -x509 -new -days 3650 -key token-ca.key -subj "/CN=disk-trustee AS token root" -out token-ca.pem
  openssl ecparam -name prime256v1 -genkey -noout -out token.key
  openssl req -new -key token.key -subj "/CN=disk-trustee AS" -out token.csr
  openssl x509 -req -days 365 -in token.csr -CA token-ca.pem -CAkey token-ca.key -CAcreateserial -out token-cert.pem 2>/dev/null
  cat token-cert.pem token-ca.pem > token-cert-chain.pem
fi
# 3. HTTPS: a CA (pinned by the FDE agent in the image and by kbs-client) and the KBS certificate
if [ ! -s kbs-ca.crt ]; then
  openssl req -x509 -new -nodes -newkey rsa:3072 -days 3650 -keyout kbs-ca.key -subj "/CN=disk-trustee KBS CA" -out kbs-ca.crt
fi
if [ ! -s kbs.crt ]; then
  printf 'subjectAltName=%s,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "$SAN" > kbs.ext
  openssl req -new -nodes -newkey rsa:3072 -keyout kbs.key -subj "/CN=$HOST" -out kbs.csr
  openssl x509 -req -days 365 -in kbs.csr -CA kbs-ca.crt -CAkey kbs-ca.key -CAcreateserial -extfile kbs.ext -out kbs.crt 2>/dev/null
fi
for f in admin.key admin.pub admin-token token.key token-ca.key token-cert-chain.pem kbs-ca.key kbs-ca.crt kbs.key kbs.crt; do
  [ -s "$f" ] || { echo "keys/$f is missing while files made with it exist: delete the files of its group in $DIR/keys (admin.*, token*, kbs-ca.*, or kbs.*) and run again" >&2; exit 1; }
done
grep -q "does match" <<<"$(openssl x509 -in kbs.crt -noout "${CHECK[@]}")" \
  || { echo "keys/kbs.crt was made for another host: delete $DIR/keys/kbs.crt and kbs.key, then run again" >&2; exit 1; }
chmod 600 admin.key admin-token token.key token-ca.key kbs.key kbs-ca.key
chmod 644 admin.pub token-cert-chain.pem kbs-ca.crt kbs.crt
umask 022

# 4. configuration
cat > "$DIR/config/as-config.json" <<EOF
{
    "storage_backend": {
        "storage_type": "LocalFs",
        "backends": { "local_fs": { "dir_path": "/opt/confidential-containers/attestation-service" } }
    },
    "rvps_config": { "type": "GrpcRemote", "address": "http://$N-rvps:50003" },
    "attestation_token_broker": {
        "duration_min": 5,
        "signer": { "key_path": "$U/token.key", "cert_path": "$U/token-cert-chain.pem" }
    },
    "verifier_config": {
        "dcap_verifier": { "collateral_service": "$PCS_URL", "tcb_update_type": "early" }
    }
}
EOF
cat > "$DIR/config/kbs-config.toml" <<EOF
session_storage_type = "Memory"
[http_server]
sockets = ["0.0.0.0:8080"]
private_key = "$U/kbs.key"
certificate = "$U/kbs.crt"

[attestation_token]
trusted_certs_paths = ["$U/token-cert-chain.pem"]

[attestation_service]
type = "coco_as_grpc"
as_addr = "http://$N-as:50004"
pool_size = 200
timeout = 30

[admin]
authorization_mode = "AuthenticatedAuthorization"

[admin.authentication.bearer_jwt]
identity_providers = [
    { issuer = "disk-trustee", audience = "KBS", public_key_uri = "$U/admin.pub" },
]

[admin.authorization.regex_acl]
acls = [{ role = "admin", allowed_endpoints = "^/kbs/.+\$" }]

[[plugins]]
name = "resource"
storage_backend_type = "kvstorage"

[storage_backend]
storage_type = "LocalFs"

[storage_backend.backends.local_fs]
dir_path = "/opt/confidential-containers/kbs/repository"
EOF
cat > "$DIR/config/rvps.json" <<EOF
{
    "storage": {
        "storage_type": "LocalFs",
        "backends": { "local_fs": { "dir_path": "/opt/confidential-containers/attestation-service/reference_values" } }
    },
    "extractors": { "swid_extractor": {} }
}
EOF

# 5. containers. Only the KBS is published on the host; the AS and the RVPS are reached on the network only.
PROXY=()
P=${https_proxy:-${HTTPS_PROXY:-}}
[ -z "$P" ] || PROXY=(-e "https_proxy=$P" -e "HTTPS_PROXY=$P")
"$CTR" network inspect "$N-net" >/dev/null 2>&1 || "$CTR" network create "$N-net" >/dev/null
for c in kbs as rvps; do "$CTR" rm -f "$N-$c" >/dev/null 2>&1 || true; done
# only the files each container's configuration names (as-config.json, kbs-config.toml), read-only
K=$DIR/keys
AS_KEYS=(-v "$K/token.key:$U/token.key:ro,z" -v "$K/token-cert-chain.pem:$U/token-cert-chain.pem:ro,z")
KBS_KEYS=(-v "$K/kbs.key:$U/kbs.key:ro,z" -v "$K/kbs.crt:$U/kbs.crt:ro,z"
  -v "$K/token-cert-chain.pem:$U/token-cert-chain.pem:ro,z" -v "$K/admin.pub:$U/admin.pub:ro,z")
"$CTR" run -d --name "$N-rvps" --network "$N-net" --restart always -e RUST_LOG=info \
  -v "$DIR/config/rvps.json:/etc/rvps.json:ro,Z" \
  -v "$DIR/data/rvps:/opt/confidential-containers/attestation-service/reference_values:Z" \
  "$IMG_RVPS" rvps --config /etc/rvps.json --address 0.0.0.0:50003 >/dev/null
"$CTR" run -d --name "$N-as" --network "$N-net" --restart always -e "RUST_LOG=$AS_LOG" \
  "${PROXY[@]}" -e "no_proxy=$NP" -e "NO_PROXY=$NP" \
  -v "$DIR/config/as-config.json:/etc/attestation-service/config.json:ro,Z" \
  "${AS_KEYS[@]}" \
  -v "$DIR/data/as:/opt/confidential-containers/attestation-service:Z" \
  "$IMG_AS" grpc-as --socket 0.0.0.0:50004 --config-file /etc/attestation-service/config.json >/dev/null
"$CTR" run -d --name "$N-kbs" --network "$N-net" --restart always -e RUST_LOG=info \
  -p "$PORT:8080" \
  -v "$DIR/config/kbs-config.toml:/etc/kbs/kbs-config.toml:ro,Z" \
  "${KBS_KEYS[@]}" \
  -v "$DIR/data/kbs:/opt/confidential-containers/kbs/repository:Z" \
  "$IMG_KBS" /usr/local/bin/kbs --config-file /etc/kbs/kbs-config.toml >/dev/null
# podman starts --restart containers after a reboot only with this unit, and Podman 4.9 (Ubuntu 24.04) only those
# with "always": its podman-restart.service filters on restart-policy=always and skips "unless-stopped"
[ "$CTR" != podman ] || systemctl enable --now podman-restart.service >/dev/null 2>&1 || true

echo "== waiting for the KBS"
code=000
for _ in $(seq 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' --noproxy '*' --cacert "$DIR/keys/kbs-ca.crt" \
    --resolve "$HOST:$PORT:127.0.0.1" -H 'Content-Type: application/json' -d '{}' \
    "https://$HOST:$PORT/kbs/v0/auth" || true)
  [ "$code" = 000 ] || break
  sleep 1
done
"$CTR" ps --filter "name=$N-" --format '{{.Names}} {{.Status}}'
[ "$code" != 000 ] || { echo "the KBS doesn't answer on https://$HOST:$PORT (tried on 127.0.0.1); logs: $CTR logs $N-kbs" >&2; exit 1; }
echo "KBS answers over HTTPS with the pinned CA (POST /kbs/v0/auth: $code)"
echo "AS log level: $AS_LOG (read the log with: $CTR logs $N-as)"
echo
echo "For kbs-client and make-encrypted-image.sh (copy the two files to the preparation host):"
echo "  KBS_URL=https://$HOST:$PORT"
echo "  KBS_CERT=$DIR/keys/kbs-ca.crt"
echo "  KBS_ADMIN_TOKEN=$DIR/keys/admin-token   (full admin access to this KBS: protect it like the disk keys)"
