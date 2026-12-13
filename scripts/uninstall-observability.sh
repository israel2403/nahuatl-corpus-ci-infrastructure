#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
helm_bin=$(command -v helm) || { printf 'helm not found in PATH\n' >&2; exit 1; }
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n observability "$@"; }
for release in fluent-bit grafana loki opensearch-dashboards opensearch; do
    sudo -n env KUBECONFIG=/etc/rancher/k3s/k3s.yaml "$helm_bin" uninstall "$release" \
        -n observability --ignore-not-found --wait
done
kubectl delete -f k8s/manifests/observability/ --ignore-not-found
printf 'Delete the OpenSearch and Loki PVCs and their stored logs? [y/N] '
if read -r answer && [[ $answer == y || $answer == Y ]]; then
    kubectl delete pvc -l 'nahuatl.dev/log-data in (opensearch,loki)' --ignore-not-found
fi
