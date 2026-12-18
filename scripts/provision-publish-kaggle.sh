#!/usr/bin/env bash
# Copies the corpus-export S3 identity into the lambdas namespace for publish-kaggle, without
# printing it. The Kaggle token is separate: nsecret inject KAGGLE_JSON (README, "Kaggle dataset").
set +x
set -euo pipefail
umask 077
kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }
scratch=$(mktemp -d); trap 'rm -rf -- "$scratch"' EXIT
for key in accessKey secretKey; do
    kubectl -n storage get secret s3-corpus-export -o "jsonpath={.data.$key}" | base64 -d > "$scratch/$key"
    [[ -s $scratch/$key ]] || { printf 'storage/s3-corpus-export has no %s\n' "$key" >&2; exit 1; }
done
kubectl -n lambdas create secret generic s3-corpus-export --from-file="$scratch/accessKey" \
    --from-file="$scratch/secretKey" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
printf 'lambdas/s3-corpus-export is in place.\n'
