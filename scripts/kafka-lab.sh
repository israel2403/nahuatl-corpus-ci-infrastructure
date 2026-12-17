#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077

usage() {
    printf 'Usage: %s produce <n> | consume <lab-group> | groups\n' "$0" >&2
    exit 2
}

action=${1:-}
argument=${2:-}
case "$action" in
    produce) [[ $# == 2 && $argument =~ ^[1-9][0-9]*$ ]] || usage ;;
    consume) [[ $# == 2 && $argument =~ ^lab-[A-Za-z0-9._-]+$ ]] || usage ;;
    groups) [[ $# == 1 ]] || usage ;;
    *) usage ;;
esac

kubectl() { sudo -n /usr/local/bin/k3s kubectl -n kafka "$@"; }
pod="kafka-lab-$(openssl rand -hex 8)"
trap 'kubectl delete pod "$pod" --ignore-not-found --wait=false >/dev/null' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

kubectl create -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: kafka
  labels: {app: kafka-lab}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  nodeSelector: {tier: platform}
  tolerations:
    - {key: nahuatl.dev/internal, operator: Equal, value: "true", effect: NoSchedule}
  containers:
    - name: kafka-cli
      image: quay.io/strimzi/kafka:1.3.1-kafka-4.3.2
      command: [sleep, infinity]
      resources:
        requests: {cpu: 25m, memory: 64Mi}
        limits: {cpu: 500m, memory: 128Mi}
      volumeMounts:
        - {name: credentials, mountPath: /credentials, readOnly: true}
        - {name: ca, mountPath: /ca, readOnly: true}
        - {name: client, mountPath: /client}
  volumes:
    - name: credentials
      secret:
        secretName: lab
        items: [{key: sasl.jaas.config, path: sasl.jaas.config}]
    - name: ca
      secret:
        secretName: platform-cluster-ca-cert
        items: [{key: ca.crt, path: ca.crt}]
    - name: client
      emptyDir: {medium: Memory, sizeLimit: 1Mi}
YAML
kubectl wait --for=condition=Ready "pod/$pod" --timeout=3m >/dev/null

# Pass only the operation and its public argument to the container.
kubectl exec "$pod" -- /bin/bash -ec '
umask 077
properties=$(mktemp /client/kafka.XXXXXX)
trap '\''rm -f -- "$properties"'\'' EXIT
{
    printf "%s\n" security.protocol=SASL_SSL sasl.mechanism=SCRAM-SHA-512 \
        ssl.truststore.type=PEM ssl.truststore.location=/ca/ca.crt
    printf "sasl.jaas.config="
    cat /credentials/sasl.jaas.config
    printf "\n"
} > "$properties"
export KAFKA_HEAP_OPTS="-Xms24m -Xmx40m"
export KAFKA_JVM_PERFORMANCE_OPTS="-XX:+UseSerialGC -XX:ReservedCodeCacheSize=16m -XX:ActiveProcessorCount=1"
bootstrap=platform-kafka-bootstrap:9093
bin=/opt/kafka/bin

case "$1" in
    produce)
        set -o pipefail
        seq "$2" | awk "{printf \"%s:exercise message %s\\n\", \$1, \$1}" |
            "$bin/kafka-console-producer.sh" --sync --bootstrap-server "$bootstrap" --topic lab.exercise \
                --command-config "$properties" --reader-property parse.key=true --reader-property key.separator=: \
                --command-property buffer.memory=4194304 --command-property enable.idempotence=false
        ;;
    consume)
        "$bin/kafka-console-consumer.sh" --bootstrap-server "$bootstrap" --topic lab.exercise \
            --group "$2" --from-beginning --command-config "$properties" \
            --formatter-property print.partition=true --formatter-property print.offset=true --formatter-property print.key=true
        ;;
    groups)
        command=("$bin/kafka-consumer-groups.sh" --bootstrap-server "$bootstrap" --command-config "$properties")
        groups=$("${command[@]}" --list)
        while IFS= read -r group; do
            if [[ $group == lab-* ]]; then
                "${command[@]}" --describe --group "$group"
            fi
        done <<< "$groups"
        ;;
esac
' -- "$action" "$argument"
