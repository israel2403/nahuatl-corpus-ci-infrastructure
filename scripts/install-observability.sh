#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n observability "$@"; }
helm() { sudo -n env KUBECONFIG=/etc/rancher/k3s/k3s.yaml helm "$@"; }

mode=${1:-install}
case "$mode" in install|--render) ;; *) printf 'Usage: %s [--render]\n' "$0" >&2; exit 2;; esac
if [[ $mode == --render ]]; then
    # Local validation with the caller's Helm. No kubeconfig or sudo required.
    unset -f helm
fi

helm repo add opensearch-project https://opensearch-project.github.io/helm-charts
helm repo add fluent https://fluent.github.io/helm-charts
helm repo add grafana https://grafana.github.io/helm-charts
helm repo update

deploy() {
    local release=$1 chart=$2 version=$3
    local args=( "$release" "$chart" -n observability --version "$version" -f "k8s/helm/${release}-values.yaml" )
    if [[ $mode == --render ]]; then
        helm template "${args[@]}"
    else
        helm upgrade --install "${args[@]}" --wait --timeout 10m
    fi
}

if [[ $mode == install ]]; then
    scripts/provision-observability-secrets.sh
    kubectl apply -f k8s/manifests/observability/networkpolicy.yaml -f k8s/manifests/observability/configmaps.yaml
fi
deploy opensearch opensearch-project/opensearch 3.11.0
deploy opensearch-dashboards opensearch-project/opensearch-dashboards 3.10.0
deploy loki grafana/loki 7.6.0
deploy grafana grafana/grafana 10.5.15
if [[ $mode == install ]]; then
    kubectl delete job observability-setup --ignore-not-found
    kubectl apply -f k8s/manifests/observability/setup-job.yaml
    kubectl wait --for=condition=complete job/observability-setup --timeout=5m
fi
deploy fluent-bit fluent/fluent-bit 0.59.0
