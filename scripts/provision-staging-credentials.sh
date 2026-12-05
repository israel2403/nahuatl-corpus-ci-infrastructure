#!/usr/bin/env bash
# Run on isra-server with access to both Vagrant VMs.
set -euo pipefail
umask 077
infra_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

(
  cd "$infra_dir/k8s"
  vagrant ssh -c 'sudo /usr/local/bin/k3s kubectl config view --minify --raw --flatten -o jsonpath="{.clusters[0].cluster.certificate-authority-data}"' > "$scratch/ca.b64"
  vagrant ssh -c 'sudo /usr/local/bin/k3s kubectl -n identity-staging create token jenkins-staging --duration=6h' > "$scratch/token"
  vagrant ssh -c 'cat /home/vagrant/staging-tls/tls.crt' > "$scratch/kong.crt"
)

python3 - "$scratch" <<'PY'
import base64
import json
import sys
from pathlib import Path

scratch = Path(sys.argv[1])
ca = (scratch / "ca.b64").read_text().strip()
token = (scratch / "token").read_text().strip()
cert = (scratch / "kong.crt").read_bytes()
assert b"-----BEGIN CERTIFICATE-----" in base64.b64decode(ca, validate=True)
assert len(token.split(".")) == 3
assert cert.startswith(b"-----BEGIN CERTIFICATE-----")
kubeconfig = {
    "apiVersion": "v1", "kind": "Config",
    "clusters": [{"name": "staging", "cluster": {
        "server": "https://192.168.121.212:6443", "certificate-authority-data": ca
    }}],
    "users": [{"name": "jenkins-staging", "user": {"token": token}}],
    "contexts": [{"name": "staging", "context": {
        "cluster": "staging", "user": "jenkins-staging", "namespace": "identity-staging"
    }}],
    "current-context": "staging",
}
script = """
import com.cloudbees.hudson.plugins.folder.Folder
import com.cloudbees.hudson.plugins.folder.properties.FolderCredentialsProvider
import com.cloudbees.plugins.credentials.CredentialsScope
import com.cloudbees.plugins.credentials.SecretBytes
import com.cloudbees.plugins.credentials.domains.Domain
import jenkins.model.Jenkins
import org.jenkinsci.plugins.plaincredentials.impl.FileCredentialsImpl

def folder = Jenkins.get().getItemByFullName('staging', Folder)
assert folder != null : 'Missing staging folder'
def store = Jenkins.get().getExtensionList(FolderCredentialsProvider).get(0).getStore(folder)
def domain = Domain.global()
def upsert = { credential ->
    def current = store.getCredentials(domain).find { it.id == credential.id }
    def changed = current == null ? store.addCredentials(domain, credential) :
        store.updateCredentials(domain, current, credential)
    assert changed : "Failed to write credential ${credential.id}"
    println "Provisioned ${credential.id}"
}
def fileCredential = { id, filename, value ->
    new FileCredentialsImpl(CredentialsScope.GLOBAL, id, 'Managed staging credential',
        filename, SecretBytes.fromBytes(Base64.decoder.decode(value)))
}
upsert(fileCredential('staging-kong-cert', 'tls.crt', 'KONG_B64'))
upsert(fileCredential('staging-kubeconfig', 'staging.kubeconfig', 'KUBECONFIG_B64'))

println 'STAGING_CREDENTIALS_READY'
"""
script = script.replace("KONG_B64", base64.b64encode(cert).decode())
script = script.replace("KUBECONFIG_B64", base64.b64encode(json.dumps(kubeconfig).encode()).decode())
(scratch / "credentials.groovy").write_text(script)
PY

cd "$infra_dir"
vagrant ssh -c 'cd /opt/nahuatl-ci/docker && sudo docker compose exec -T jenkins-controller sh -ec '\''
umask 077
scratch=$(mktemp -d)
trap "rm -rf -- \"$scratch\"" EXIT
cat > "$scratch/credentials.groovy"
base=http://127.0.0.1:8080
auth="$JENKINS_ADMIN_ID:$JENKINS_ADMIN_PASSWORD"
crumb=$(curl -fsS --user "$auth" -c "$scratch/cookies" "$base/crumbIssuer/api/xml?xpath=concat(//crumbRequestField,%22:%22,//crumb)")
curl -fsS --user "$auth" -b "$scratch/cookies" -H "$crumb" \
    --data-urlencode "script@$scratch/credentials.groovy" "$base/scriptText" > "$scratch/result"
if ! grep -qx STAGING_CREDENTIALS_READY "$scratch/result"; then
    grep -E "^Provisioned |^(groovy|java|org)\.[A-Za-z0-9_.]+:" "$scratch/result" | cut -d: -f1 >&2 || true
    echo "Jenkins did not confirm credential provisioning." >&2
    exit 1
fi
grep "^Provisioned " "$scratch/result"
'\''' < "$scratch/credentials.groovy"
