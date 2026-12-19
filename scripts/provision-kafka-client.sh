#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

secret=kafka-client
case "${1:-}" in
    identity-service) namespace=identity-staging ;;
    recording-service) namespace=recording-staging ;;
    review-service) namespace=review-staging ;;
    corpus-service) namespace=corpus ;;
    goals-service) namespace=goals ;;
    notification-service) namespace=notifications ;;
    admin-api) namespace=admin-staging ;;
    # Phase 7a log pipeline: three users share the observability namespace.
    # They log in with a client certificate (listener mtls, 9094), not a password.
    fluent-bit-logs|logs-to-loki|logs-to-opensearch|logs-to-splunk) namespace=observability; secret="kafka-$1"; mtls=1 ;;
    # Phase 8b: the audio-cleaning worker is a librdkafka client too.
    audio-cleaning-service) namespace=audio-cleaning; mtls=1 ;;
    *) printf 'Usage: %s identity-service|recording-service|review-service|corpus-service|goals-service|notification-service|admin-api|fluent-bit-logs|logs-to-loki|logs-to-opensearch|logs-to-splunk|audio-cleaning-service\n' "$0" >&2; exit 2 ;;
esac
if [[ $# != 1 ]]; then
    printf 'Expected exactly one service name.\n' >&2
    exit 2
fi

kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

if [[ -n ${mtls:-} ]]; then
    files=(user.crt user.key ca.crt)
    read_ok() {
        kubectl -n kafka get secret "$1" -o jsonpath='{.data.user\.crt}' | base64 -d > "$scratch/user.crt" &&
        kubectl -n kafka get secret "$1" -o jsonpath='{.data.user\.key}' | base64 -d > "$scratch/user.key"
    }
else
    files=(password ca.crt)
    read_ok() { kubectl -n kafka get secret "$1" -o jsonpath='{.data.password}' | base64 -d > "$scratch/password"; }
fi
if ! read_ok "$1" || ! {
    kubectl -n kafka get secret platform-cluster-ca-cert -o jsonpath='{.data.ca\.crt}' |
        base64 -d > "$scratch/ca.crt"
} || ! for f in "${files[@]}"; do [[ -s "$scratch/$f" ]] || exit 1; done; then
    printf 'Could not read the Kafka client credentials.\n' >&2
    exit 1
fi

# Server-side apply avoids copying credential data into the last-applied annotation.
if ! {
    kubectl -n "$namespace" create secret generic "$secret" \
        $(for f in "${files[@]}"; do printf -- '--from-file=%s ' "$scratch/$f"; done) --dry-run=client -o json |
        kubectl -n "$namespace" apply --server-side -f -
} >/dev/null 2>&1; then
    printf 'Could not provision %s in %s.\n' "$secret" "$namespace" >&2
    exit 1
fi
