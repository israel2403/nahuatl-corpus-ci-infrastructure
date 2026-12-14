#!/usr/bin/env bash
set +x
set -euo pipefail

if [[ $# != 1 ]]; then
    printf 'Usage: %s recording-service|review-service|corpus-service|goals-service|notification-service\n' "$0" >&2
    exit 2
fi
case "$1" in
    recording-service) namespace=recording-staging ;;
    review-service) namespace=review-staging ;;
    corpus-service) namespace=corpus ;;
    goals-service) namespace=goals ;;
    notification-service) namespace=notifications ;;
    *) printf 'Unknown Kafka client service.\n' >&2; exit 2 ;;
esac

kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }

# Copy the encoded values over stdin. Server-side apply avoids a second copy
# of the credentials in the last-applied annotation.
if ! {
    kubectl -n kafka get secret "$1" platform-cluster-ca-cert -o json |
        python3 -c '
import json
import sys

namespace, user = sys.argv[1:]
data = {secret["metadata"]["name"]: secret["data"] for secret in json.load(sys.stdin)["items"]}
password = data[user]["password"]
ca = data["platform-cluster-ca-cert"]["ca.crt"]
if not password or not ca:
    sys.exit(1)
json.dump({
    "apiVersion": "v1",
    "kind": "Secret",
    "metadata": {"name": "kafka-client", "namespace": namespace},
    "type": "Opaque",
    "data": {"password": password, "ca.crt": ca},
}, sys.stdout)
' "$namespace" "$1" |
        kubectl -n "$namespace" apply --server-side -f -
} >/dev/null 2>&1; then
    printf 'Could not provision kafka-client in %s.\n' "$namespace" >&2
    exit 1
fi
