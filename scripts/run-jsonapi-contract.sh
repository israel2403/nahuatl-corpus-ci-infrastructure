#!/bin/sh
set -eu
umask 077
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
script=$(mktemp)
trap 'rm -f "$script"' EXIT
python3 - "$root/k8s/manifests/drills/jsonapi-contract.yaml" > "$script" <<'PY'
import sys
import yaml
with open(sys.argv[1]) as source:
    print(next(yaml.safe_load_all(source))["data"]["jsonapi-contract.sh"])
PY
BASE_URL=${BASE_URL:-https://nahuatl-api.duckdns.org} CONNECT_TO=${CONNECT_TO-} HOST_HEADER=${HOST_HEADER-} sh "$script"
