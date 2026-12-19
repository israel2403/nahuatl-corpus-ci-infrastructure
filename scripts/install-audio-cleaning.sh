#!/usr/bin/env bash
# Phase 8b: the audio-cleaning Kafka worker in namespace audio-cleaning.
# Needs: the namespace (platform-namespaces.yaml), the KafkaUser audio-cleaning-service and the
# topics audio.cleaned / audio.cleaned.dlq (kafka/), and the S3 identity audio-cleaning (storage).
set +x
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
manifests="$here/../k8s/manifests/audio-cleaning"
kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }

# Credentials are copied Secret to Secret on the cluster; they never pass through this shell's output.
"$here/provision-kafka-client.sh" audio-cleaning-service
"$here/provision-s3-client.sh" audio-cleaning audio-cleaning
kubectl apply -f "$manifests/networkpolicy.yaml" -f "$manifests/rbac-jenkins.yaml"
kubectl apply -f "$manifests/worker.yaml"
kubectl -n audio-cleaning rollout status deployment/audio-cleaning-service --timeout=5m
