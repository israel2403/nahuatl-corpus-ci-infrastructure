#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
helm_bin=$(command -v helm) || { printf 'helm not found in PATH\n' >&2; exit 1; }
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n kafka "$@"; }
manifests=k8s/manifests/kafka
kubectl delete -f "$manifests/kafka-ui.yaml" --ignore-not-found --timeout=5m
if [[ -n $(kubectl get crd kafkas.kafka.strimzi.io --ignore-not-found -o name) ]]; then
    # Detach the topic resources while their operator is still running.
    # Deleting a managed KafkaTopic would delete its records before the PVC prompt.
    topics=$(kubectl get -f "$manifests/topics.yaml" --ignore-not-found -o name)
    if [[ -n $topics ]]; then
        mapfile -t topic_names <<< "$topics"
        kubectl annotate "${topic_names[@]}" strimzi.io/managed=false --overwrite
        kubectl wait --for=condition=Unmanaged --timeout=5m "${topic_names[@]}"
        kubectl delete "${topic_names[@]}" --ignore-not-found --timeout=5m
    fi
    kubectl delete -f "$manifests/kafka.yaml" --ignore-not-found --timeout=5m
    kubectl delete -f "$manifests/users.yaml" --ignore-not-found --timeout=5m
fi
sudo -n env KUBECONFIG=/etc/rancher/k3s/k3s.yaml "$helm_bin" uninstall strimzi-kafka-operator \
    -n kafka --ignore-not-found --wait --timeout 5m
kubectl delete -f "$manifests/networkpolicy.yaml" --ignore-not-found
printf 'Delete the platform Kafka PVC and its stored data? [y/N] '
if read -r answer && [[ $answer == y || $answer == Y ]]; then
    kubectl delete pvc -l 'strimzi.io/cluster=platform' --ignore-not-found
fi
