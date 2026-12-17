#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
helm_bin=$(command -v helm) || { printf 'helm not found in PATH\n' >&2; exit 1; }
helm() { sudo -n env KUBECONFIG=/etc/rancher/k3s/k3s.yaml "$helm_bin" "$@"; }
kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }
manifest=k8s/manifests/monitoring

if [[ -z $(kubectl get namespace monitoring --ignore-not-found -o name) ]]; then
    exit 0
fi
if [[ -n $(kubectl -n observability get configmap platform-metrics-dashboards --ignore-not-found -o name) ]]; then
    # Grafana's Loki provisioning remains on the base values.
    helm upgrade grafana grafana-community/grafana --namespace observability --version 15.0.0 \
        --reset-values --values k8s/helm/grafana-values.yaml --wait --timeout 5m
fi
kubectl delete --ignore-not-found -f "$manifest/grafana-dashboards.yaml" -f "$manifest/blackbox.yaml" \
    -f "$manifest/mongodb-exporter.yaml" -f "$manifest/mongo-user-job.yaml" \
    -f "$manifest/seaweedfs.yaml" -f "$manifest/rules.yaml"
helm uninstall metrics --namespace monitoring --ignore-not-found --wait --timeout 5m
kubectl delete --ignore-not-found -f "$manifest/networkpolicy.yaml"
