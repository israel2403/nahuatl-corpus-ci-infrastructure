# Nahuatl corpus CI test infrastructure

This repository contains the libvirt VM definitions, Rocky Linux provisioning,
Docker Compose stack, Jenkins Configuration as Code, and host automation for
the test environment. The linked Identity Service repository owns its
[GitHub Actions workflows](https://github.com/israel2403/identity-service/tree/main/.github/workflows)
and Jenkinsfiles.

## Set up the CI host

1. Install Vagrant with the libvirt provider, KVM/libvirt, and rsync. Register
   the verified Rocky box using the instructions below.
2. Clone this repository to `~/Projects/nahuatl-corpus-ci-infrastructure` on the
   libvirt host. Run `vagrant up --provider=libvirt` from the repository root.
   Vagrant syncs the source to `/vagrant` in the guest.
3. In the guest, copy `/vagrant/docker` into `/opt/nahuatl-ci` and create
   `/opt/nahuatl-ci/docker/.env` from `.env.example`. Set a Jenkins password
   and Docker Hub credential. Keep the live file private. Create it with
   restrictive permissions, for example with `umask 077`.
4. From `/opt/nahuatl-ci/docker`, start Jenkins with
   `docker compose up -d --build jenkins-controller jenkins-dind`.
   Use the SSH tunnel in the runbook to open Jenkins, get the inbound agent
   secret for the configured node, and set `JENKINS_AGENT_SECRET` in `.env`.
   Start the agent with `docker compose up -d --build jenkins-agent`.
   Register the optional GitHub runner with a fresh token before starting
   `github-runner`.
5. To install the existing host automation, copy the reviewed files under
   `host/` to their corresponding locations under your home directory.
   Run `systemctl --user daemon-reload` and enable
   `nahuatl-ci-tunnel.service` if you want the tunnel on login. See the
   [startup and shutdown runbook](JENKINS-SHUTDOWN-AND-NEXT-DAY-STARTUP.md).

## Recreate staging

The Vagrantfile under `k8s/` creates the staging VM. The source snapshot has
no K3s installer or Kubernetes manifests. A fresh environment still needs K3s,
the `identity-staging` namespace, the `jenkins-staging` service account with
deployment permissions, and the Kong TLS certificate. The credential refresh
script expects the certificate at `/home/vagrant/staging-tls/tls.crt` in the
staging guest. Update the API address in the script to match the new guest and
its certificate.

The optional Compose profiles also require guest-local `.env.staging-agent`
and `.env.staging-runner` files. Set `JENKINS_SECRET` to the inbound staging
node secret in the first, and `RUNNER_TOKEN` to a fresh registration token in
the second. Provision any Jenkins automation users and GitHub Actions secrets
for the new instance. Install the optional credential refresh units from
`units/` only after the cluster and Jenkins are reachable.

VM IDs, generated Vagrant SSH keys, live environment files, Jenkins volumes
and existing runner registrations are machine-local. Vagrant will generate
new state for both VMs. This repository captures the reviewed source and
configuration, so it does not restore the previous test instance's data.

## Rocky Linux 9 Vagrant box

- **Local box name:** `rocky9-ci`
- **Provider:** `libvirt`
- **Architecture:** `x86_64`
- **Release:** Rocky Linux 9.8
- **Image build:** `20260525.0`
- **Source URL:** https://dl.rockylinux.org/pub/rocky/9/images/x86_64/Rocky-9-Vagrant-Libvirt-9.8-20260525.0.x86_64.vagrant.libvirt.box
- **SHA-256:** `cb00248ee045fa24070d78820a5b5c8e549141b7a652166ffdbfea4924b37f9b`
- **Signing key fingerprint:** `21CB 256A E16F C54C 6E65 2949 702D 426D 350D 275D`

### Download and verify

Run from the repository root:

~~~bash
BASE='https://dl.rockylinux.org/pub/rocky/9/images/x86_64'
BOX='Rocky-9-Vagrant-Libvirt-9.8-20260525.0.x86_64.vagrant.libvirt.box'

curl -fLO "$BASE/$BOX"
curl -fLO "$BASE/$BOX.CHECKSUM"
curl -fLO "$BASE/$BOX.CHECKSUM.asc"

curl -fLo RPM-GPG-KEY-Rocky-9 \
  https://dl.rockylinux.org/pub/rocky/RPM-GPG-KEY-Rocky-9

gpg --show-keys --with-fingerprint RPM-GPG-KEY-Rocky-9
~~~

Confirm that the fingerprint matches the value above and Rocky’s
[official signing key documentation](https://rockylinux.org/resources/gpg-key-info).
Then verify the checksum signature:

~~~bash
gpg --import RPM-GPG-KEY-Rocky-9
gpg --verify "$BOX.CHECKSUM.asc" "$BOX.CHECKSUM"
~~~

Require `Good signature` before proceeding. A warning about an uncertified
key is expected when GPG owner trust has not been configured; verify the
fingerprint explicitly.

Check the downloaded box:

~~~bash
sha256sum --check "$BOX.CHECKSUM"
~~~

Expected result:

~~~text
Rocky-9-Vagrant-Libvirt-9.8-20260525.0.x86_64.vagrant.libvirt.box: OK
~~~

Stop if signature verification fails or the checksum does not match.

### Register the box

After successful verification:

~~~bash
vagrant box add rocky9-ci "./$BOX" --provider=libvirt
vagrant box list
~~~

If `rocky9-ci` already exists and needs to be replaced with this verified
download, add `--force` to the `vagrant box add` command.

Keep the checksum and signature files for reproducibility. If the image
filename changes, verify the replacement against its own signed checksum
and update this record.
