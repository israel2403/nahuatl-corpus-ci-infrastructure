#!/usr/bin/env bash
set +x
set -euo pipefail
umask 077
kc() {
    if [[ -n ${KUBECTL:-} ]]; then $KUBECTL "$@"; return; fi
    local quoted
    quoted=$(printf '%q ' "$@")
    ssh rocky "sudo -n /usr/local/bin/k3s kubectl $quoted"
}

rotate=false
case "$#:${1:-}" in
    0:) ;;
    1:--rotate-session) rotate=true ;;
    *) printf 'Usage: %s [--rotate-session]\n' "$0" >&2; exit 2 ;;
esac

unset username password confirmation
trap 'unset username password confirmation' EXIT
IFS= read -rs -p 'Lock username (hidden, Enter for default): ' username
printf '\n'
username=${username:-tepetl}
[[ $username != *:* ]] || { printf 'Basic usernames cannot contain a colon.\n' >&2; exit 1; }
IFS= read -rs -p 'Lock password: ' password
printf '\n'
IFS= read -rs -p 'Repeat password: ' confirmation
printf '\n'
(( ${#password} >= 16 )) || { printf 'Use at least 16 characters.\n' >&2; exit 1; }
[[ $password == "$confirmation" ]] || { printf 'Passwords differ.\n' >&2; exit 1; }
unset confirmation

# Encode stdin only. Suppress client diagnostics that could include rejected Secret data.
write_secret() {
    python3 -c '
import base64, json, sys
name = sys.argv[1]
metadata = dict(name=name, namespace="admin-staging")
raw = sys.stdin.buffer.read()
if name == "admin-lock-credential":
    metadata["labels"] = {"konghq.com/credential": "basic-auth"}
    username, password = raw.split(b"\0")
    fields = dict(username=username, password=password)
else:
    key = raw.strip()
    if len(base64.b64decode(key, validate=True)) < 48:
        sys.exit(1)
    config = dict(secret=key.decode(), cookie_name="tepetl_admin_lock",
                  cookie_secure=True, cookie_http_only=True, cookie_same_site="Strict",
                  cookie_path="/", rolling_timeout=3600, idling_timeout=1800,
                  absolute_timeout=43200, remember=False, storage="cookie")
    fields = dict(config=json.dumps(config).encode())
data = {k: base64.b64encode(v).decode() for k, v in fields.items()}
print(json.dumps(dict(apiVersion="v1", kind="Secret", metadata=metadata, data=data)))
' "$1" | kc "$2" -f - >/dev/null 2>&1 || {
        printf 'Could not write %s. Check cluster access and permissions.\n' "$1" >&2
        return 1
    }
}

existing=$(kc -n admin-staging get secret admin-lock-session-config --ignore-not-found -o name </dev/null)
printf '%s\0%s' "$username" "$password" | write_secret admin-lock-credential apply
unset username password
printf 'Applied lock credentials.\n'
if [[ -z $existing ]]; then
    openssl rand -base64 48 | write_secret admin-lock-session-config create
    printf 'Created session configuration.\n'
elif [[ $rotate == true ]]; then
    openssl rand -base64 48 | write_secret admin-lock-session-config apply
    printf 'Rotated session key. Existing lock sessions will expire on reload.\n'
else
    printf 'Kept existing lock sessions.\n'
fi
