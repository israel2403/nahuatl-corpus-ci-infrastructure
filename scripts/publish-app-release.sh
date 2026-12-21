#!/usr/bin/env bash
# Publishes a new Tepetl APK: copies it to the download server, then registers the release in admin-api so
# the apps see it at GET /api/v1/app-releases/latest. Run it from a machine with ssh access to the cluster.
#   scripts/publish-app-release.sh <apk> <versionCode> <versionName> <minVersionCode> "<notas en español>"
# A minVersionCode above the current one forces older apps to update (identity answers 426 below it).
# The admin password is asked for without echo and only sent to identity; nothing secret is written to disk.
set +x
set -euo pipefail
umask 077

if [[ $# != 5 ]]; then
    printf 'Usage: %s <apk> <versionCode> <versionName> <minVersionCode> "<notas>"\n' "$0" >&2
    exit 2
fi
apk=$1 code=$2 name=$3 min=$4 notes=$5
api=https://nahuatl-api.duckdns.org
# kubectl on the cluster through ssh. ssh joins its arguments into one remote command line, so each argument is
# quoted here; otherwise rocky's shell would run redirections like "cat > file" on rocky instead of in the pod.
kc() {
    if [[ -n ${KUBECTL:-} ]]; then $KUBECTL "$@"; return; fi
    local quoted
    quoted=$(printf '%q ' "$@")
    ssh rocky "sudo -n /usr/local/bin/k3s kubectl $quoted"
}
[[ -f $apk ]] || { printf 'No such file: %s\n' "$apk" >&2; exit 2; }
[[ $code =~ ^[1-9][0-9]{0,8}$ && $min =~ ^[0-9]{1,9}$ && $min -le $code ]] || { printf 'Bad version numbers.\n' >&2; exit 2; }
apksigner=$(command -v apksigner || ls -d "${ANDROID_HOME:-$HOME/Android/Sdk}"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -1 || true)
if [[ -n $apksigner ]]; then
    "$apksigner" verify --print-certs "$apk" | grep -m1 'certificate SHA-256 digest' || { printf 'APK is not signed.\n' >&2; exit 1; }
else
    printf 'Note: apksigner not found; the APK signature was not checked here (Android checks it on install).\n' >&2
fi
sha=$(sha256sum "$apk" | cut -d' ' -f1)
size=$(stat -c %s "$apk")

pod=$(kc -n admin-staging get pod -l app=app-downloads -o 'jsonpath={.items[0].metadata.name}')
# Streaming the APK into "kubectl exec -i" over ssh truncates it (kubectl closes when its input ends), so the
# APK goes to rocky with scp first and into the pod with kubectl cp from there.
if [[ -n ${KUBECTL:-} ]]; then
    kc -n admin-staging cp "$apk" "$pod:/srv/app/.upload-$code"
else
    staged=$(ssh rocky mktemp)
    scp -q "$apk" "rocky:$staged"
    kc -n admin-staging cp "$staged" "$pod:/srv/app/.upload-$code" || { ssh rocky rm -f "$staged"; exit 1; }
    ssh rocky rm -f "$staged"
fi
remote=$(kc -n admin-staging exec "$pod" -- sha256sum "/srv/app/.upload-$code" | cut -d' ' -f1)
[[ $remote == "$sha" ]] || { printf 'Upload corrupted (hash differs); nothing published.\n' >&2; exit 1; }
kc -n admin-staging exec "$pod" -- sh -c "mv /srv/app/.upload-$code /srv/app/tepetl-$code.apk"
curl -fsS -o /dev/null "$api/app/tepetl-$code.apk" -r 0-0 || { printf 'The file is not reachable at %s\n' "$api/app/tepetl-$code.apk" >&2; exit 1; }

read -r -p 'Admin email: ' email
read -r -s -p 'Admin password: ' password; printf '\n'
token=$(python3 -c '
import json, sys, urllib.request
email, password, api = sys.stdin.read().split("\n", 2)
body = json.dumps({"data": {"type": "sessions", "attributes": {"email": email, "password": password}}}).encode()
req = urllib.request.Request(api.strip() + "/api/v1/sessions", body, {"Content-Type": "application/vnd.api+json", "Accept": "application/vnd.api+json"})
print(json.load(urllib.request.urlopen(req, timeout=20))["data"]["attributes"]["accessToken"])
' <<< "$email
$password
$api")
unset password

# admin-api's publish route is not public: reach it through a short-lived port-forward over ssh.
ip=$(kc -n admin-staging get svc admin-api -o 'jsonpath={.spec.clusterIP}')
ssh -f -N -o ExitOnForwardFailure=yes -L 127.0.0.1:18092:"$ip":3000 rocky
trap 'pkill -f "18092:$ip:3000" || true' EXIT
python3 -c '
import json, sys, urllib.request, urllib.error
token, code, name, mn, sha, size, notes = sys.stdin.read().split("\n", 6)
attrs = {"versionCode": int(code), "versionName": name, "minVersionCode": int(mn), "sha256": sha, "size": int(size),
         "downloadUrl": f"https://nahuatl-api.duckdns.org/app/tepetl-{code}.apk", "notes": notes.rstrip("\n")}
req = urllib.request.Request("http://127.0.0.1:18092/api/v1/admin/app-releases",
    json.dumps({"data": {"type": "app-releases", "attributes": attrs}}).encode(),
    {"Content-Type": "application/vnd.api+json", "Accept": "application/vnd.api+json", "Authorization": "Bearer " + token})
try:
    with urllib.request.urlopen(req, timeout=20) as r: print("Published:", r.status)
except urllib.error.HTTPError as e:
    print("admin-api refused the release:", e.code, json.load(e).get("errors", [{}])[0].get("code")); sys.exit(1)
' <<< "$token
$code
$name
$min
$sha
$size
$notes"
unset token
# The stable link for first installs (WhatsApp invites) follows the newest published release.
kc -n admin-staging exec "$pod" -- sh -c "cp /srv/app/tepetl-$code.apk /srv/app/.tepetl.apk && mv /srv/app/.tepetl.apk /srv/app/tepetl.apk"
# A release that raises the minimum also raises identity's gate, so phones below it get "Actualiza la app" at their
# next sign-in or token refresh (within about 15 minutes of use). The gate only goes up, never down.
gate=$(kc -n identity-staging get configmap identity-app-policy --ignore-not-found -o 'jsonpath={.data.minVersionCode}')
if (( min > ${gate:-0} )); then
    kc -n identity-staging create configmap identity-app-policy --from-literal=minVersionCode="$min" \
        --dry-run=client -o yaml | kc apply -f - >/dev/null
    kc -n identity-staging rollout restart deployment/identity-service >/dev/null
    kc -n identity-staging rollout status deployment/identity-service --timeout=5m >/dev/null
    printf 'Minimum version now %s: older apps must update.\n' "$min"
else
    printf 'Minimum version unchanged (%s).\n' "${gate:-0}"
fi
curl -fsS "$api/api/v1/app-releases/latest" | python3 -c 'import json,sys; a=json.load(sys.stdin)["data"]["attributes"]; print("Latest now:", a["versionCode"], a["versionName"])'
