#!/usr/bin/env bash
# Phase 6: install or update LocalStack on rocky2 and its in-cluster Service.
# Run from the laptop checkout. Needs: ssh hosts `rocky` (kubectl) and `rocky2` (passwordless sudo),
# the Secret lambdas/localstack-auth (nsecret inject, see README), and the images already loaded on rocky2
# (rocky2's internet is slow: docker pull here, then `docker save IMAGE | ssh rocky2 'sudo podman load'`).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

for image in docker.io/localstack/localstack:latest docker.io/alpine/socat:1.8.0.3 public.ecr.aws/lambda/python:3.13; do
    ssh rocky2 "sudo podman image exists $image" || { printf 'Load %s on rocky2 first.\n' "$image" >&2; exit 1; }
done

# The auth token goes from the Secret to a root-only env file on rocky2 without being printed.
ssh rocky 'kubectl -n lambdas get secret localstack-auth -o jsonpath="{.data.LOCALSTACK_AUTH_TOKEN}"' \
    | base64 -d | sed 's/^/LOCALSTACK_AUTH_TOKEN=/' \
    | ssh rocky2 'sudo install -d -m 700 /etc/localstack && sudo sh -c "umask 077; cat > /etc/localstack/auth.env; echo >> /etc/localstack/auth.env"'

tar -C host/rocky2 -cf - etc | ssh rocky2 'sudo tar -C / --no-same-owner -xf - && sudo restorecon -R /etc/containers/systemd /etc/systemd/system/flannel-udp-checksum.service'

ssh rocky2 'set -e
sudo install -d -m 750 /var/lib/localstack
sudo semanage fcontext -a -t container_file_t "/var/lib/localstack(/.*)?" 2>/dev/null || true
sudo restorecon -R /var/lib/localstack
sudo systemctl enable --now podman.socket
# Lambda containers (Podman bridge) must reach cluster DNS and Services like the pods do.
sudo firewall-cmd -q --permanent --zone=trusted --add-source=10.88.0.0/16
sudo firewall-cmd -q --permanent --zone=public --add-rich-rule="rule family=ipv4 source address=192.168.1.66 port port=4566 protocol=tcp accept"
sudo firewall-cmd -q --reload
sudo systemctl daemon-reload
sudo systemctl enable --now flannel-udp-checksum.service
sudo systemctl restart localstack.service
sleep 5
sudo systemctl restart localstack-proxy.service
for i in $(seq 1 60); do curl -sf http://192.168.1.20:4566/_localstack/health >/dev/null && break; sleep 3; done
curl -sf http://192.168.1.20:4566/_localstack/health >/dev/null'

kubectl_apply() { ssh rocky 'kubectl apply -f -' >/dev/null; }
cat k8s/manifests/lambdas/namespace.yaml k8s/manifests/lambdas/localstack-service.yaml | kubectl_apply
kubectl_apply < k8s/manifests/lambdas/storage-networkpolicy.yaml
printf 'LocalStack is up on rocky2 and reachable in the cluster at http://localstack.lambdas.svc.cluster.local:4566\n'
