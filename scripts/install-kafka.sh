#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
helm_bin=$(command -v helm) || { printf 'helm not found in PATH\n' >&2; exit 1; }
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n kafka "$@"; }
helm() { sudo -n env KUBECONFIG=/etc/rancher/k3s/k3s.yaml "$helm_bin" "$@"; }
manifests=k8s/manifests/kafka

scripts/provision-kafka-secrets.sh
kubectl apply -f "$manifests/networkpolicy.yaml"
helm repo add strimzi https://strimzi.io/charts/
helm repo update strimzi
helm upgrade --install strimzi-kafka-operator strimzi/strimzi-kafka-operator \
    --namespace kafka --version 1.3.1 -f k8s/helm/strimzi-values.yaml --wait --timeout 5m
kubectl wait --for=condition=Established --timeout=2m \
    crd/kafkas.kafka.strimzi.io crd/kafkanodepools.kafka.strimzi.io \
    crd/kafkatopics.kafka.strimzi.io crd/kafkausers.kafka.strimzi.io

kubectl apply -f "$manifests/kafka.yaml"
kubectl wait --for=condition=Ready --timeout=10m kafka/platform
kubectl apply -f "$manifests/topics.yaml" -f "$manifests/users.yaml"
kubectl wait --for=condition=Ready --timeout=5m -f "$manifests/topics.yaml" -f "$manifests/users.yaml"
kubectl apply -f "$manifests/kafka-ui.yaml"
kubectl rollout status deployment/kafka-ui --timeout=5m
