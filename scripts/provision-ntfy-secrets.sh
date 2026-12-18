#!/usr/bin/env bash
# Creates the ntfy Secrets in namespace monitoring, once:
#   ntfy-server        server.yml with users, ACLs and the Alertmanager token (password hashes only)
#   ntfy-phone         username/password the owner types into the ntfy phone app
#   ntfy-alertmanager  token Alertmanager sends as "Authorization: Bearer"
# Values are generated here and never printed. Run on rocky (needs docker for ntfy's bcrypt hasher).
# To rotate, delete the three Secrets and run again, then restart ntfy and Alertmanager.
set +x
set -euo pipefail
umask 077
image=binwiederhier/ntfy:v2.38.4@sha256:921f9adcb8687d2e72904519b572f7dafdcba51fc37984d0df5466c88ec15559
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n monitoring "$@"; }
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

existing=0
for name in ntfy-server ntfy-phone ntfy-alertmanager; do
    if [[ -n $(kubectl get secret "$name" --ignore-not-found -o name) ]]; then
        existing=$((existing + 1))
    fi
done
if [[ $existing == 3 ]]; then
    printf 'ntfy Secrets already exist; nothing to do.\n'
    exit 0
elif [[ $existing != 0 ]]; then
    printf 'Only some ntfy Secrets exist. Delete ntfy-server, ntfy-phone and ntfy-alertmanager, then run again.\n' >&2
    exit 1
fi

random_lower() { LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c "$1" || true; }
hash_password() {
    # ntfy reads the password twice from stdin; it never appears in a process list.
    printf '%s\n%s\n' "$1" "$1" | docker run --rm -i --network none "$image" user hash 2>/dev/null
}

phone_password=$(random_lower 32)
alertmanager_password=$(random_lower 32)   # never used to log in; the token is
token="tk_$(random_lower 29)"
phone_hash=$(hash_password "$phone_password")
alertmanager_hash=$(hash_password "$alertmanager_password")
unset alertmanager_password
[[ $phone_hash == '$2'* && $alertmanager_hash == '$2'* && ${#token} == 32 ]] || {
    printf 'Could not generate ntfy credentials.\n' >&2; exit 1; }

cat > "$scratch/server.yml" <<EOF
base-url: https://ntfy.nahuatl-api.duckdns.org
listen-http: ":8080"
# Phones come through Kong (k8s/manifests/monitoring/ntfy-public.yaml): rate limits use the
# client address Kong appends to X-Forwarded-For.
behind-proxy: true
cache-file: /var/lib/ntfy/cache.db
cache-duration: 72h
auth-file: /var/lib/ntfy/user.db
auth-default-access: deny-all
auth-users:
  - "phone:${phone_hash}:user"
  - "alertmanager:${alertmanager_hash}:user"
auth-access:
  - "phone:alerts:read-only"
  - "phone:heartbeat:read-only"
  - "alertmanager:alerts:write-only"
  - "alertmanager:heartbeat:write-only"
auth-tokens:
  - "alertmanager:${token}:alertmanager"
template-dir: /etc/ntfy/templates
enable-signup: false
enable-login: true
web-root: disable
log-level: info
EOF
printf 'phone' > "$scratch/username"
printf '%s' "$phone_password" > "$scratch/password"
printf '%s' "$token" > "$scratch/token"
unset phone_password token

kubectl create secret generic ntfy-server --from-file="$scratch/server.yml" >/dev/null
kubectl create secret generic ntfy-phone --from-file="$scratch/username" --from-file="$scratch/password" >/dev/null
kubectl create secret generic ntfy-alertmanager --from-file="$scratch/token" >/dev/null
printf 'Created ntfy-server, ntfy-phone and ntfy-alertmanager.\n'
