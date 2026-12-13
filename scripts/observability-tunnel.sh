#!/usr/bin/env bash
set -euo pipefail
# -tt gives the remote side a terminal, so closing the tunnel (Ctrl-C) hangs up and stops the
# port-forwards on Rocky too.
exec ssh -tt -o ExitOnForwardFailure=yes \
    -L 127.0.0.1:5601:127.0.0.1:5601 -L 127.0.0.1:3000:127.0.0.1:3000 rocky '
set -eu
sudo -n /usr/local/bin/k3s kubectl -n observability port-forward svc/opensearch-dashboards 5601:5601 &
first=$!
trap "kill $first 2>/dev/null || true" EXIT
sudo -n /usr/local/bin/k3s kubectl -n observability port-forward svc/grafana 3000:80 &
second=$!
trap "kill $first $second 2>/dev/null || true" EXIT
wait -n "$first" "$second"
'
