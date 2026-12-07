#!/usr/bin/env bash
set -euo pipefail

dnf install -y git curl ca-certificates openssh-server rsync firewalld policycoreutils
update-ca-trust
systemctl enable --now sshd firewalld
firewall-cmd --permanent --add-service=ssh
firewall-cmd --reload

if [ "$(getenforce)" != "Enforcing" ]; then
  echo 'SELinux must be Enforcing. Correct the box configuration and reboot before proceeding.' >&2
  exit 1
fi

install -d -o vagrant -g vagrant -m 0750 /opt/nahuatl-ci
