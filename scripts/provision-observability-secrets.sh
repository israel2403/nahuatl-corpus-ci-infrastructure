#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n observability "$@"; }
exists() {
    local found
    found=$(kubectl get secret "$1" --ignore-not-found -o name) || exit 1
    [[ -n $found ]]
}
create() {
    local name=$1
    shift
    if ! kubectl create secret generic "$name" "$@" >/dev/null 2>&1; then
        printf 'Could not create Secret %s\n' "$name" >&2
        exit 1
    fi
}
read_password() {
    kubectl get secret "$1" -o jsonpath='{.data.password}' | base64 -d
}
security=observability-opensearch-security
if exists "$security"; then
    # OpenSearch keeps its security index on disk. Replacing just one password
    # would break authentication against that index.
    for name in observability-opensearch-admin observability-dashboards-server observability-fluent-bit-writer; do
        if ! exists "$name"; then
            printf 'Restore missing Secret %s from backup before continuing.\n' "$name" >&2
            exit 1
        fi
    done
fi

for entry in opensearch-admin:admin dashboards-server:dashboards_server fluent-bit-writer:fluent_bit metrics-reader:metrics_reader grafana-admin:admin; do
    name=observability-${entry%:*}
    if ! exists "$name"; then
        printf '%s' "${entry#*:}" > "$scratch/username"
        openssl rand -hex 32 | tr -d '\n' > "$scratch/password"
        create "$name" --from-file="$scratch/username" --from-file="$scratch/password"
    fi
done

if ! exists "$security"; then
    mkdir "$scratch/security"
    cd "$scratch/security"
    for type in internalusers roles rolesmapping actiongroups tenants nodesdn whitelist audit allowlist; do
        file=$type.yml
        case "$type" in internalusers) file=internal_users.yml;; actiongroups) file=action_groups.yml;; rolesmapping) file=roles_mapping.yml;; nodesdn) file=nodes_dn.yml;; esac
        printf '_meta: {type: "%s", config_version: 2}\n' "$type" > "$file"
    done
    for entry in opensearch-admin:admin dashboards-server:dashboards_server fluent-bit-writer:fluent_bit metrics-reader:metrics_reader; do
        username=${entry#*:}
        hash=$(read_password "observability-${entry%:*}" | htpasswd -niBC 12 "$username")
        printf '%s:\n  hash: "%s"\n  reserved: true\n' "$username" "${hash#*:}" >> internal_users.yml
    done
    cat >> roles.yml <<'YAML'
logs_writer:
  cluster_permissions: ["indices:data/write/bulk"]
  index_permissions:
    - index_patterns: ["logs-*"]
      allowed_actions:
        - "create_index"
        - "indices:data/write/bulk*"
        - "indices:data/write/index*"
# Phase 7b: the Prometheus exporter reads cluster health and node stats only.
metrics_reader:
  cluster_permissions: ["cluster_monitor"]
YAML
    cat >> roles_mapping.yml <<'YAML'
all_access:
  users: [admin]
kibana_server:
  users: [dashboards_server]
logs_writer:
  users: [fluent_bit]
metrics_reader:
  users: [metrics_reader]
YAML
    cat > config.yml <<'YAML'
_meta: {type: "config", config_version: 2}
config:
  dynamic:
    kibana:
      multitenancy_enabled: true
      server_username: dashboards_server
      index: '.kibana'
    http:
      anonymous_auth_enabled: false
    authc:
      basic_internal_auth_domain:
        http_enabled: true
        transport_enabled: true
        order: 0
        http_authenticator: {type: basic, challenge: true}
        authentication_backend: {type: intern}
YAML
    create "$security" --from-file="$scratch/security"
fi

if ! exists observability-opensearch-tls; then
    openssl req -x509 -newkey rsa:3072 -noenc -days 1825 -sha256 \
        -subj '/CN=Nahuatl logs CA' -addext 'basicConstraints=critical,CA:TRUE' \
        -keyout "$scratch/ca.key" -out "$scratch/ca.crt" 2>/dev/null
    openssl req -new -newkey rsa:3072 -noenc -subj '/CN=opensearch' \
        -keyout "$scratch/tls.key" -out "$scratch/node.csr" 2>/dev/null
    cat > "$scratch/tls.ext" <<'EXT'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=DNS:opensearch,DNS:opensearch.observability,DNS:opensearch.observability.svc,DNS:opensearch.observability.svc.cluster.local
EXT
    openssl x509 -req -in "$scratch/node.csr" -CA "$scratch/ca.crt" -CAkey "$scratch/ca.key" \
        -CAcreateserial -days 1825 -sha256 -extfile "$scratch/tls.ext" -out "$scratch/tls.crt"
    create observability-opensearch-tls --from-file="$scratch/ca.crt" \
        --from-file="$scratch/tls.crt" --from-file="$scratch/tls.key"
fi
if ! exists observability-opensearch-ca; then
    kubectl get secret observability-opensearch-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > "$scratch/ca.crt"
    create observability-opensearch-ca --from-file="$scratch/ca.crt"
fi
