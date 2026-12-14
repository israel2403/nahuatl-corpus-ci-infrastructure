#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n corpus "$@"; }

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

create() {
    local name=$1
    shift
    if ! kubectl create secret generic "$name" "$@" >/dev/null 2>&1; then
        printf 'Could not create Secret %s.\n' "$name" >&2
        exit 1
    fi
}

for entry in admin:corpus-admin corpus-service:corpus-service backup:corpus-backup; do
    name=mongodb-${entry%:*}
    existing=$(kubectl get secret "$name" --ignore-not-found -o name)
    if [[ -n $existing ]]; then
        continue
    fi
    username=${entry#*:}
    printf '%s' "$username" > "$scratch/username"
    openssl rand -hex 32 | tr -d '\n' > "$scratch/password"
    args=(--from-file="$scratch/username" --from-file="$scratch/password")
    if [[ $name == mongodb-corpus-service ]]; then
        # Hex passwords need no URI escaping.
        printf 'mongodb://%s:%s@mongodb-client.corpus.svc:27017/corpus?replicaSet=rs0&authSource=corpus' \
            "$username" "$(<"$scratch/password")" > "$scratch/uri"
        args+=(--from-file="$scratch/uri")
    fi
    create "$name" "${args[@]}"
done

existing=$(kubectl get secret mongodb-keyfile --ignore-not-found -o name)
if [[ -z $existing ]]; then
    openssl rand -base64 64 | tr -d '\n' > "$scratch/keyfile"
    create mongodb-keyfile --from-file="$scratch/keyfile"
fi
