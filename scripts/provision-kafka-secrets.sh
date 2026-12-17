#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n kafka "$@"; }

existing=$(kubectl get secret kafka-ui-login --ignore-not-found -o name)
if [[ -n $existing ]]; then
    exit 0
fi

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
openssl rand -hex 32 | tr -d '\n' > "$scratch/password"
if ! kubectl create secret generic kafka-ui-login --from-file="$scratch/password" >/dev/null 2>&1; then
    # Another invocation may have created the same Secret.
    existing=$(kubectl get secret kafka-ui-login --ignore-not-found -o name)
    if [[ -z $existing ]]; then
        printf 'Could not create Secret kafka-ui-login.\n' >&2
        exit 1
    fi
fi
