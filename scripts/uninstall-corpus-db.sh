#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n corpus "$@"; }
manifests=k8s/manifests/corpus

kubectl delete cronjob mongodb-backup --ignore-not-found --cascade=foreground --timeout=5m
kubectl delete job mongodb-init --ignore-not-found --timeout=5m
kubectl delete -f "$manifests/mongodb.yaml" --ignore-not-found --cascade=foreground --timeout=5m
kubectl delete -f "$manifests/scripts.yaml" -f "$manifests/networkpolicy.yaml" --ignore-not-found

claim=$(kubectl get pvc data-mongodb-0 --ignore-not-found -o name)
if [[ -z $claim ]]; then
    exit 0
fi
printf 'Deleting %s permanently loses the primary corpus database.\n' "$claim"
printf 'Type DELETE to remove it, or press Enter to keep it.\n'
if read -r answer && [[ $answer == DELETE ]]; then
    kubectl delete "$claim"
fi
