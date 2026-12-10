#!/usr/bin/env bash
# Generate etcd mTLS identities. Run from repository root.
# Defaults cover etcd single-node alias and local three-member HA names.
# Multi-host: pass member=address, e.g. etcd-primary=10.0.0.11
# Keep tls/etcd/ca/ca.key offline; distribute only per-host identity directories.
set -euo pipefail
out=./tls/etcd days=825
while getopts ':o:d:h' opt; do
  case "$opt" in
    o) out=$OPTARG ;;
    d) days=$OPTARG ;;
    h) echo "Usage: $0 [-o output-dir] [-d days] [member=address ...]"; exit 0 ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))
if [ "$#" -eq 0 ]; then set -- etcd etcd-primary etcd-standby etcd-witness; fi
command -v openssl >/dev/null || { echo 'openssl required' >&2; exit 1; }
umask 077
# Work dir is a relative path under $out (not /tmp) and the CA subject comes
# from a config file (not -subj): both break with Git Bash on Windows, where
# openssl.exe does not understand MSYS paths such as /tmp/... or /CN=...
ca="$out/ca"
mkdir -p "$ca"
work="$out/.work.$$"
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT
if [ ! -s "$ca/ca.key" ] || [ ! -s "$ca/ca.crt" ]; then
  cat > "$work/ca.cnf" <<EOF
[req]
distinguished_name=dn
prompt=no
x509_extensions=ext
[dn]
CN=pg-nexus-etcd-ca
[ext]
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
EOF
  openssl req -x509 -new -nodes -sha256 -days 3650 -newkey ec \
    -pkeyopt ec_paramgen_curve:prime256v1 -config "$work/ca.cnf" \
    -keyout "$ca/ca.key" -out "$ca/ca.crt"
  chmod 600 "$ca/ca.key"
  chmod 644 "$ca/ca.crt"
fi

make_cert() {
  local name=$1 usage=$2 san=${3:-} dir stem
  dir="$out/$name"
  mkdir -p "$dir"
  stem=client
  if [ "$usage" = server ]; then
    stem=server
    cat > "$work/cert.cnf" <<EOF
[req]
distinguished_name=dn
prompt=no
[dn]
CN=$name
[ext]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=$san
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
EOF
  else
    cat > "$work/cert.cnf" <<EOF
[req]
distinguished_name=dn
prompt=no
[dn]
CN=$name
[ext]
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=clientAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
EOF
  fi
  openssl req -new -nodes -sha256 -newkey ec \
    -pkeyopt ec_paramgen_curve:prime256v1 -config "$work/cert.cnf" \
    -keyout "$dir/$stem.key" -out "$work/$name.csr"
  openssl x509 -req -sha256 -days "$days" -in "$work/$name.csr" \
    -CA "$ca/ca.crt" -CAkey "$ca/ca.key" \
    -set_serial "0x$(openssl rand -hex 16)" \
    -extfile "$work/cert.cnf" -extensions ext -out "$dir/$stem.crt"
  cp "$ca/ca.crt" "$dir/ca.crt"
  chmod 600 "$dir/$stem.key"
  chmod 644 "$dir/$stem.crt" "$dir/ca.crt"
}

for spec in "$@"; do
  name=${spec%%=*}
  address=
  [ "$spec" = "$name" ] || address=${spec#*=}
  case "$name" in ''|ca|patroni|prometheus|*/*) echo 'invalid member name' >&2; exit 2 ;; esac
  san="DNS:$name,DNS:localhost,IP:127.0.0.1"
  if [ -n "$address" ]; then
    case "$address" in
      *:*) san="$san,IP:$address" ;;
      [0-9]*.[0-9]*.[0-9]*.[0-9]*) san="$san,IP:$address" ;;
      *) san="$san,DNS:$address" ;;
    esac
  fi
  make_cert "$name" server "$san"
done
make_cert patroni client
make_cert prometheus client
echo "Generated member and client identities. Keep $ca/ca.key offline."
