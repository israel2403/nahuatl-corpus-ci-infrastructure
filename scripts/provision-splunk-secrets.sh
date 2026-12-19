#!/usr/bin/env bash
# Phase 7c: Secrets for the Splunk Free study. Creates only what is missing; prints no secret values.
#   splunk/splunk-admin        password   Splunk's admin password (the Free licence has no login,
#                                         but the image requires one at first start)
#   splunk/splunk-hec          token      HTTP Event Collector token
#   splunk/splunk-hec-tls      server.pem certificate and key HEC serves (CN splunk-hec.splunk.svc)
#                              ca.crt
#   observability/splunk-hec   token, ca.crt for the logs-to-splunk forwarder
set +x
set -euo pipefail
umask 077
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }
exists() {
    local found
    found=$(kubectl -n "$1" get secret "$2" --ignore-not-found -o name) || exit 1
    [[ -n $found ]]
}
create() {
    local namespace=$1 name=$2
    shift 2
    if ! kubectl -n "$namespace" create secret generic "$name" "$@" >/dev/null 2>&1; then
        printf 'Could not create Secret %s/%s\n' "$namespace" "$name" >&2
        exit 1
    fi
}

if ! exists splunk splunk-admin; then
    openssl rand -hex 32 | tr -d '\n' > "$scratch/password"
    create splunk splunk-admin --from-file="$scratch/password"
fi

if ! exists splunk splunk-hec; then
    tr -d '\n' < /proc/sys/kernel/random/uuid > "$scratch/token"
    create splunk splunk-hec --from-file="$scratch/token"
fi

if ! exists splunk splunk-hec-tls; then
    # A private CA used once: its key is discarded, so it can sign nothing else.
    openssl req -x509 -newkey rsa:3072 -noenc -days 825 -sha256 \
        -subj '/CN=Nahuatl Splunk HEC CA' -addext 'basicConstraints=critical,CA:TRUE' \
        -keyout "$scratch/ca.key" -out "$scratch/ca.crt" 2>/dev/null
    openssl req -new -newkey rsa:3072 -noenc -subj '/CN=splunk-hec.splunk.svc' \
        -keyout "$scratch/tls.key" -out "$scratch/tls.csr" 2>/dev/null
    cat > "$scratch/tls.ext" <<'EXT'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:splunk-hec,DNS:splunk-hec.splunk,DNS:splunk-hec.splunk.svc,DNS:splunk-hec.splunk.svc.cluster.local
EXT
    openssl x509 -req -in "$scratch/tls.csr" -CA "$scratch/ca.crt" -CAkey "$scratch/ca.key" \
        -CAcreateserial -days 825 -sha256 -extfile "$scratch/tls.ext" -out "$scratch/tls.crt" 2>/dev/null
    # Splunk reads the certificate and its key from one PEM file.
    cat "$scratch/tls.crt" "$scratch/tls.key" > "$scratch/server.pem"
    create splunk splunk-hec-tls --from-file="$scratch/server.pem" --from-file="$scratch/ca.crt"
fi

if ! exists observability splunk-hec; then
    kubectl -n splunk get secret splunk-hec -o jsonpath='{.data.token}' | base64 -d > "$scratch/token"
    kubectl -n splunk get secret splunk-hec-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > "$scratch/ca.crt"
    create observability splunk-hec --from-file="$scratch/token" --from-file="$scratch/ca.crt"
fi
