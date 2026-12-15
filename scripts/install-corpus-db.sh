#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n corpus "$@"; }
manifests=k8s/manifests/corpus

scripts/provision-corpus-secrets.sh
scripts/provision-corpus-metrics-secret.sh
kubectl apply -f "$manifests/networkpolicy.yaml" -f "$manifests/scripts.yaml"
kubectl apply -f "$manifests/mongodb.yaml"
kubectl rollout status statefulset/mongodb --timeout=7m

kubectl delete job mongodb-init --ignore-not-found --timeout=2m
kubectl apply -f "$manifests/init-job.yaml"
if ! kubectl wait --for=condition=complete job/mongodb-init --timeout=7m; then
    printf 'MongoDB setup failed. Inspect the mongodb-init Job and StatefulSet.\n' >&2
    exit 1
fi
kubectl apply -f "$manifests/backup-cronjob.yaml"
