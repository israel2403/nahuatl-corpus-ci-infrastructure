#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
helm_bin=$(command -v helm) || { printf 'helm not found in PATH\n' >&2; exit 1; }
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n storage "$@"; }
helm() { sudo -n env KUBECONFIG=/etc/rancher/k3s/k3s.yaml "$helm_bin" "$@"; }
manifests=k8s/manifests/storage

scripts/provision-storage-secrets.sh
kubectl apply -f "$manifests/networkpolicy.yaml" -f "$manifests/services.yaml" -f "$manifests/scripts.yaml"
helm repo add seaweedfs https://seaweedfs.github.io/seaweedfs/helm
helm repo update seaweedfs
helm upgrade --install seaweedfs seaweedfs/seaweedfs --namespace storage \
    --version 4.57.0 -f k8s/helm/seaweedfs-values.yaml --wait --timeout 10m

kubectl delete job storage-setup --ignore-not-found --timeout=2m
kubectl apply -f "$manifests/setup-job.yaml"
if ! kubectl wait --for=condition=complete job/storage-setup --timeout=9m; then
    printf 'Storage setup failed. Inspect the storage-setup Job log.\n' >&2
    exit 1
fi
kubectl apply -f "$manifests/backup-cronjob.yaml"
