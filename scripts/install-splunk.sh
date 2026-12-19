#!/usr/bin/env bash
# Phase 7c: Splunk Free study on rocky2, fed from Kafka logs.raw (README, "Splunk Free study").
# Needs: k8s/manifests/platform-namespaces.yaml (namespace splunk), the Kafka cluster with user
# logs-to-splunk (scripts/install-kafka.sh) and the observability namespace.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }

kubectl get namespace splunk >/dev/null
kubectl -n kafka wait --for=condition=Ready kafkauser/logs-to-splunk --timeout=2m
scripts/provision-splunk-secrets.sh
scripts/provision-kafka-client.sh logs-to-splunk
# The NetworkPolicies come first: the Free licence has no login.
kubectl apply -f k8s/manifests/splunk/splunk.yaml
kubectl -n splunk rollout status statefulset/splunk --timeout=20m
kubectl apply -f k8s/manifests/splunk/logs-to-splunk.yaml
kubectl -n observability rollout status deployment/logs-to-splunk --timeout=5m
