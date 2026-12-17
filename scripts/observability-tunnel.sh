#!/usr/bin/env bash
set -euo pipefail
# -tt gives the remote side a terminal, so closing the tunnel (Ctrl-C) hangs up and stops the
# port-forwards on Rocky too.
exec ssh -tt -o ExitOnForwardFailure=yes \
    -L 127.0.0.1:5601:127.0.0.1:5601 -L 127.0.0.1:3000:127.0.0.1:3000 \
    -L 127.0.0.1:8080:127.0.0.1:8080 -L 127.0.0.1:8888:127.0.0.1:8888 \
    -L 127.0.0.1:9090:127.0.0.1:19090 -L 127.0.0.1:9093:127.0.0.1:19093 \
    -L 127.0.0.1:27017:127.0.0.1:27017 rocky '
set -eu
sudo -n /usr/local/bin/k3s kubectl -n observability port-forward svc/opensearch-dashboards 5601:5601 &
first=$!
trap "kill $first 2>/dev/null || true" EXIT
sudo -n /usr/local/bin/k3s kubectl -n observability port-forward svc/grafana 3000:80 &
second=$!
trap "kill $first $second 2>/dev/null || true" EXIT
set -- "$first" "$second"
trap "kill \"\$@\" 2>/dev/null || true" EXIT
if [ -n "$(sudo -n /usr/local/bin/k3s kubectl -n kafka get svc kafka-ui --ignore-not-found -o name)" ]; then
    sudo -n /usr/local/bin/k3s kubectl -n kafka port-forward svc/kafka-ui 8080:8080 &
    set -- "$@" "$!"
fi
if [ -n "$(sudo -n /usr/local/bin/k3s kubectl -n storage get svc storage-filer --ignore-not-found -o name)" ]; then
    sudo -n /usr/local/bin/k3s kubectl -n storage port-forward svc/storage-filer 8888:8888 &
    set -- "$@" "$!"
fi
if [ -n "$(sudo -n /usr/local/bin/k3s kubectl -n corpus get svc mongodb-client --ignore-not-found -o name)" ]; then
    sudo -n /usr/local/bin/k3s kubectl -n corpus port-forward svc/mongodb-client 27017:27017 &
    set -- "$@" "$!"
fi
for service in prometheus alertmanager; do
    # Rocky-side ports are 1xxxx: Cockpit already listens on 9090 there.
    case "$service" in prometheus) port=9090 ;; alertmanager) port=9093 ;; esac
    if [ -n "$(sudo -n /usr/local/bin/k3s kubectl -n monitoring get svc "metrics-$service" --ignore-not-found -o name 2>/dev/null)" ]; then
        sudo -n /usr/local/bin/k3s kubectl -n monitoring port-forward "svc/metrics-$service" "1$port:$port" &
        set -- "$@" "$!"
    fi
done
wait -n "$@"
'
