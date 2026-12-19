#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

helm_bin=$(command -v helm) || { printf 'helm not found in PATH\n' >&2; exit 1; }
mode=${1:-install}
case "$mode" in
    install|--render) ;;
    *) printf 'Usage: %s [--render]\n' "$0" >&2; exit 2 ;;
esac

helm() {
    if [[ $mode == --render ]]; then
        "$helm_bin" "$@"
    else
        sudo -n env KUBECONFIG=/etc/rancher/k3s/k3s.yaml "$helm_bin" "$@"
    fi
}

kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }
manifest=k8s/manifests/monitoring
stack=(metrics prometheus-community/kube-prometheus-stack --namespace monitoring
    --version 96.2.2 --values k8s/helm/metrics-values.yaml)
grafana=(grafana grafana-community/grafana --namespace observability --version 15.0.0
    --values k8s/helm/grafana-values.yaml --values k8s/helm/grafana-metrics-values.yaml)

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update
helm repo add grafana-community https://grafana-community.github.io/helm-charts --force-update
helm repo update prometheus-community grafana-community
if [[ $mode == --render ]]; then
    helm template "${stack[@]}" --include-crds
    helm template "${grafana[@]}"
    exit
fi

kubectl -n observability get deployment grafana >/dev/null
kubectl -n corpus get statefulset mongodb >/dev/null
kubectl apply -f "$manifest/namespace.yaml" -f "$manifest/networkpolicy.yaml"
# Alertmanager mounts the ntfy token, so the Secret must exist before the chart rolls it out.
scripts/provision-ntfy-secrets.sh
kubectl apply -f "$manifest/ntfy.yaml"
kubectl -n monitoring rollout status deployment/ntfy --timeout=3m
helm upgrade --install "${stack[@]}" --wait --timeout 10m
kubectl wait --for=condition=Established crd/podmonitors.monitoring.coreos.com \
    crd/probes.monitoring.coreos.com crd/prometheusrules.monitoring.coreos.com --timeout=2m

scripts/provision-corpus-metrics-secret.sh
kubectl apply -f k8s/manifests/corpus/scripts.yaml
kubectl -n corpus delete job mongodb-monitor-init --ignore-not-found --timeout=2m
kubectl apply -f "$manifest/mongo-user-job.yaml"
kubectl -n corpus wait --for=condition=complete job/mongodb-monitor-init --timeout=7m
kubectl apply -f "$manifest/mongodb-exporter.yaml" -f "$manifest/blackbox.yaml" \
    -f "$manifest/seaweedfs.yaml" -f "$manifest/rules.yaml" -f "$manifest/grafana-dashboards.yaml"
kubectl -n corpus rollout status deployment/mongodb-exporter --timeout=5m
# Phase 7b: OpenSearch health and the log forwarders' metrics (user metrics_reader comes from
# scripts/provision-observability-secrets.sh).
kubectl apply -f "$manifest/opensearch-exporter.yaml"
kubectl -n observability rollout status deployment/opensearch-exporter --timeout=5m
kubectl -n monitoring rollout status deployment/blackbox --timeout=5m
for workload in prometheus-metrics-prometheus alertmanager-metrics-alertmanager; do
    kubectl -n monitoring wait --for=create "statefulset/$workload" --timeout=5m
    kubectl -n monitoring rollout status "statefulset/$workload" --timeout=5m
done
helm upgrade "${grafana[@]}" --wait --timeout 5m
