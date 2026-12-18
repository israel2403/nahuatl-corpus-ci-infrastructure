#!/usr/bin/env bash
# Creates the first ADMIN account in identity-staging with identity-service's own "bootstrap-admin"
# mode: it runs migrations, registers the account through the normal registration code (so the
# outbox publishes it to identity.users) and exits. If any ADMIN already exists it does nothing.
#
#   scripts/bootstrap-identity-admin.sh <email> "<full name>"
#
# The password is generated here into Secret identity-bootstrap-admin and never printed. Read it on
# rocky with:
#   sudo -n /usr/local/bin/k3s kubectl -n identity-staging get secret identity-bootstrap-admin \
#     -o jsonpath='{.data.password}' | base64 -d
set +x
set -euo pipefail
umask 077
[[ $# == 2 && $1 == *@* && -n $2 ]] || { printf 'Usage: %s <email> "<full name>"\n' "$0" >&2; exit 2; }
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n identity-staging "$@"; }
scratch=$(mktemp -d)
job=identity-bootstrap-admin
cleanup() {
    kubectl delete job "$job" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    kubectl delete networkpolicy postgres-from-bootstrap-admin --ignore-not-found >/dev/null 2>&1 || true
    rm -rf -- "$scratch"
}
trap cleanup EXIT

if [[ -z $(kubectl get secret identity-bootstrap-admin --ignore-not-found -o name) ]]; then
    printf '%s' "$1" > "$scratch/email"
    printf '%s' "$2" > "$scratch/fullname"
    # Mixed classes so any password policy accepts it.
    printf '%s' "$(openssl rand -base64 24 | tr -d '/+=\n' | head -c 24)Aa1-" > "$scratch/password"
    kubectl create secret generic identity-bootstrap-admin --from-file="$scratch/email" \
        --from-file="$scratch/fullname" --from-file="$scratch/password" >/dev/null
fi

# The Job runs identity's exact image and settings, minus the web server, under its own label so the
# Service never routes to it; a temporary policy lets it reach the database.
kubectl apply -f - >/dev/null <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: postgres-from-bootstrap-admin, namespace: identity-staging}
spec:
  podSelector:
    matchLabels: {app: postgres}
  policyTypes: [Ingress]
  ingress:
    - from:
        - podSelector:
            matchLabels: {app: identity-bootstrap-admin}
      ports:
        - {port: 5432, protocol: TCP}
YAML
kubectl get deploy identity-service -o json | python3 -c '
import json, sys
d = json.load(sys.stdin)
pod = d["spec"]["template"]["spec"]
c = pod["containers"][0]
for k in ("readinessProbe", "livenessProbe", "startupProbe", "ports"):
    c.pop(k, None)
c["name"] = "bootstrap-admin"
c["env"] = [e for e in c.get("env", []) if e["name"] != "SPRING_PROFILES_ACTIVE"] + [
    {"name": "SPRING_PROFILES_ACTIVE", "value": "bootstrap-admin"},
] + [{"name": "BOOTSTRAP_ADMIN_" + k.upper(), "valueFrom": {"secretKeyRef": {"name": "identity-bootstrap-admin", "key": k}}}
     for k in ("email", "fullname", "password")]
pod["restartPolicy"] = "Never"
job = {"apiVersion": "batch/v1", "kind": "Job",
       "metadata": {"name": "identity-bootstrap-admin", "namespace": "identity-staging"},
       "spec": {"backoffLimit": 0, "activeDeadlineSeconds": 300, "ttlSecondsAfterFinished": 600,
                "template": {"metadata": {"labels": {"app": "identity-bootstrap-admin"}}, "spec": pod}}}
json.dump(job, sys.stdout)' > "$scratch/job.json"
kubectl delete job "$job" --ignore-not-found >/dev/null
kubectl apply -f "$scratch/job.json" >/dev/null
if kubectl wait --for=condition=complete "job/$job" --timeout=5m >/dev/null 2>&1; then
    printf 'Bootstrap finished (an ADMIN exists now).\n'
else
    printf 'Bootstrap failed. Last log lines:\n' >&2
    kubectl logs "job/$job" --tail=20 >&2 || true
    exit 1
fi
