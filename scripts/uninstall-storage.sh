#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
helm_bin=$(command -v helm) || { printf 'helm not found in PATH\n' >&2; exit 1; }
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n storage "$@"; }

# Stop jobs before removing their S3 endpoint.
kubectl delete cronjob s3-backup --ignore-not-found --cascade=foreground --timeout=5m
kubectl delete job storage-setup --ignore-not-found --timeout=5m
sudo -n env KUBECONFIG=/etc/rancher/k3s/k3s.yaml "$helm_bin" uninstall seaweedfs \
    --namespace storage --ignore-not-found --wait --timeout 5m
kubectl delete -f k8s/manifests/storage/ --ignore-not-found

claims=$(kubectl get pvc -o name)
retained=()
while IFS= read -r claim; do
    case "$claim" in
        persistentvolumeclaim/*-seaweedfs-master-0|persistentvolumeclaim/*-seaweedfs-filer-0|persistentvolumeclaim/*-seaweedfs-volume-0)
            retained+=("$claim") ;;
    esac
done <<< "$claims"
if [[ ${#retained[@]} -eq 0 ]]; then
    exit 0
fi
printf 'Deleting the SeaweedFS PVCs permanently loses the primary audio and metadata.\n'
printf 'Type DELETE to remove these PVCs, or press Enter to keep them.\n'
printf '  %s\n' "${retained[@]}"
if read -r answer && [[ $answer == DELETE ]]; then
    kubectl delete "${retained[@]}"
fi
