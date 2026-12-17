#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

if [[ $# != 2 || ! $1 =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ || ! $2 =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    printf 'Usage: %s <identity> <namespace>\n' "$0" >&2
    exit 2
fi

kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
for key in accessKey secretKey; do
    if ! kubectl -n storage get secret "s3-$1" -o "jsonpath={.data.$key}" |
        base64 -d > "$scratch/$key" || [[ ! -s $scratch/$key ]]; then
        printf 'Could not read the S3 key pair.\n' >&2
        exit 1
    fi
done
if ! {
    kubectl -n "$2" create secret generic s3-client --from-file="$scratch/accessKey" \
        --from-file="$scratch/secretKey" --dry-run=client -o json |
        kubectl -n "$2" apply --server-side -f -
} >/dev/null 2>&1; then
    printf 'Could not provision s3-client.\n' >&2
    exit 1
fi
