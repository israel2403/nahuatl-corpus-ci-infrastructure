#!/usr/bin/env bash
# Creates the admin-api database credentials once, as Secret admin-db (username, password) in
# namespace admin-db (PostgreSQL and its backup) and in admin-staging (admin-api). The password is
# generated here and never printed. Run on rocky.
set +x
set -euo pipefail
umask 077
kubectl() { sudo -n /usr/local/bin/k3s kubectl "$@"; }
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

have() { [[ -n $(kubectl -n "$1" get secret admin-db --ignore-not-found -o name) ]]; }
if have admin-db && have admin-staging; then
    printf 'admin-db Secrets already exist; nothing to do.\n'
    exit 0
fi
if have admin-db; then
    # Copy the existing credentials: PostgreSQL was initialised with them.
    kubectl -n admin-db get secret admin-db -o jsonpath='{.data.username}' | base64 -d > "$scratch/username"
    kubectl -n admin-db get secret admin-db -o jsonpath='{.data.password}' | base64 -d > "$scratch/password"
elif have admin-staging; then
    printf 'Only admin-staging has the Secret; restore admin-db/admin-db from it or delete it first.\n' >&2
    exit 1
else
    printf 'admin' > "$scratch/username"
    openssl rand -hex 32 | tr -d '\n' > "$scratch/password"
fi
[[ -s $scratch/username && -s $scratch/password ]] || { printf 'Could not prepare credentials.\n' >&2; exit 1; }
for namespace in admin-db admin-staging; do
    have "$namespace" && continue
    kubectl -n "$namespace" create secret generic admin-db \
        --from-file="$scratch/username" --from-file="$scratch/password" >/dev/null
    printf 'Created admin-db in %s.\n' "$namespace"
done
