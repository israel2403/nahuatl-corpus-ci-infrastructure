#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n corpus "$@"; }
existing=$(kubectl get secret mongodb-monitor --ignore-not-found -o name)
if [[ -n $existing ]]; then
    exit 0
fi
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
printf '%s' corpus-monitor > "$scratch/username"
openssl rand -hex 32 | tr -d '\n' > "$scratch/password"
if ! kubectl create secret generic mongodb-monitor --from-file="$scratch/username" \
    --from-file="$scratch/password" >/dev/null 2>&1; then
    printf 'Could not create Secret mongodb-monitor.\n' >&2
    exit 1
fi
