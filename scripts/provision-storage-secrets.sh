#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
kubectl() { sudo -n /usr/local/bin/k3s kubectl -n storage "$@"; }

scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
identities=(recording-service audio-cleaning corpus-export backup admin)
config=seaweedfs-s3-identities
existing=$(kubectl get secret "$config" --ignore-not-found -o name)

for identity in "${identities[@]}"; do
    name=s3-$identity
    found=$(kubectl get secret "$name" --ignore-not-found -o name)
    if [[ -z $found ]]; then
        if [[ -n $existing ]]; then
            printf 'Restore missing Secret %s from backup before continuing.\n' "$name" >&2
            exit 1
        fi
        openssl rand -hex 10 | tr -d '\n' > "$scratch/accessKey"
        openssl rand -hex 32 | tr -d '\n' > "$scratch/secretKey"
        if ! kubectl create secret generic "$name" --from-file="$scratch/accessKey" \
            --from-file="$scratch/secretKey" >/dev/null 2>&1; then
            printf 'Could not create Secret %s.\n' "$name" >&2
            exit 1
        fi
    fi
    if [[ -z $existing ]]; then
        if ! kubectl get secret "$name" -o json > "$scratch/$identity.json"; then
            printf 'Could not read Secret %s.\n' "$name" >&2
            exit 1
        fi
    fi
done

if [[ -n $existing ]]; then
    exit 0
fi

if ! python3 - "$scratch" 2>/dev/null <<'PY'
import base64
import json
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
grants = {
    "recording-service": {"recordings": ("Read", "Write", "List")},
    "audio-cleaning": {"recordings": ("Read", "List"), "cleaned": ("Read", "Write", "List")},
    "corpus-export": {"recordings": ("Read", "List"), "cleaned": ("Read", "List"),
                      "corpus-releases": ("Read", "Write", "List")},
    "backup": {bucket: ("Read", "List") for bucket in ("recordings", "cleaned", "corpus-releases")},
    "admin": {},
}
identities = []
for name, buckets in grants.items():
    record = json.loads((root / f"{name}.json").read_text())["data"]
    credentials = {key: base64.b64decode(record[key], validate=True).decode("ascii")
                   for key in ("accessKey", "secretKey")}
    if not all(re.fullmatch(r"[a-f0-9]+", value) for value in credentials.values()):
        raise ValueError("Invalid key format")
    actions = [f"{action}:{bucket}" for bucket, access in buckets.items() for action in access]
    identities.append({"name": name, "credentials": [credentials], "actions": actions or ["Admin"]})
(root / "seaweedfs_s3_config").write_text(json.dumps({"identities": identities}))
PY
then
    printf 'Could not assemble the S3 identities.\n' >&2
    exit 1
fi
if ! kubectl create secret generic "$config" --from-file="$scratch/seaweedfs_s3_config" >/dev/null 2>&1; then
    printf 'Could not create Secret %s.\n' "$config" >&2
    exit 1
fi
