#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

case "${1:-}" in
    identity-service) namespace=identity-staging ;;
    recording-service) namespace=recording-staging ;;
    review-service) namespace=review-staging ;;
    corpus-service) namespace=corpus ;;
    goals-service) namespace=goals ;;
    notification-service) namespace=notifications ;;
    admin-api) namespace=admin-staging ;;
    *) printf 'Usage: %s identity-service|recording-service|review-service|corpus-service|goals-service|notification-service|admin-api\n' "$0" >&2; exit 2 ;;
esac
if [[ $# != 1 ]]; then
    printf 'Expected exactly one service name.\n' >&2
    exit 2
fi

kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

if ! {
    kubectl -n kafka get secret "$1" -o jsonpath='{.data.password}' |
        base64 -d > "$scratch/password"
} || ! {
    kubectl -n kafka get secret platform-cluster-ca-cert -o jsonpath='{.data.ca\.crt}' |
        base64 -d > "$scratch/ca.crt"
} || [[ ! -s "$scratch/password" || ! -s "$scratch/ca.crt" ]]; then
    printf 'Could not read both Kafka client credentials.\n' >&2
    exit 1
fi

# Server-side apply avoids copying credential data into the last-applied annotation.
if ! {
    kubectl -n "$namespace" create secret generic kafka-client \
        --from-file="$scratch/password" --from-file="$scratch/ca.crt" --dry-run=client -o json |
        kubectl -n "$namespace" apply --server-side -f -
} >/dev/null 2>&1; then
    printf 'Could not provision kafka-client in %s.\n' "$namespace" >&2
    exit 1
fi
