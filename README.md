# Nahuatl corpus CI and staging

Rocky (`192.168.0.108`) runs Jenkins and the GitHub Actions runners in Docker Compose under `/opt/nahuatl-ci/docker`. K3s runs on the same host with Traefik and ServiceLB disabled and PostgreSQL storage under `/home/k3s-storage`. Cloudflare Tunnel provides public HTTPS for the Kong route `POST /api/v1/users`. Jenkins listens on Rocky's loopback interface and the staging agent uses the private K3s API.

## Build the staging cluster

From this checkout on Rocky, with K3s and Helm installed:

```sh
kubectl apply -f k8s/manifests/00-namespaces.yaml
helm repo add kong https://charts.konghq.com
helm repo update
helm upgrade --install kong kong/ingress -n kong -f k8s/helm/kong-values.yaml --wait
```

Create the database and application Secrets using [k8s/secrets/README.md](k8s/secrets/README.md). Set the public hostname in `k8s/manifests/identity-staging/ingress.yaml`. Use the same hostname for `STAGING_PUBLIC_URL` in the service's `Jenkinsfile.staging` and for the Cloudflare public hostname route. Configure the Cloudflare route to preserve the request Host and forward to `http://kong-gateway-proxy.kong.svc.cluster.local:80`.

```sh
kubectl apply -k k8s/manifests
kubectl -n identity-staging rollout status deploy/identity-service
kubectl -n identity-staging logs deploy/identity-service
```

Look for Flyway migrations V1 and V2. The cloudflared pods need the tunnel Secret before they can start. Kong limits registration to five requests per minute per client IP. Configure Cloudflare's registration rate limit and keep bot challenges off the smoke check.

To test Kong before configuring the tunnel, run the proxy smoke check with the Ingress hostname:

```sh
HOST=api.example.invalid
kubectl -n cloudflared run --attach --rm kong-smoke --restart=Never --image=curlimages/curl -- \
  curl -si -H "Host: $HOST" -H 'Content-Type: application/vnd.api+json' \
  -H 'Accept: application/vnd.api+json' --data '{}' \
  http://kong-gateway-proxy.kong.svc.cluster.local/api/v1/users
```

Expect HTTP 400 with `INVALID_DOCUMENT`. After Cloudflare is active, repeat against `https://$HOST/api/v1/users` from outside the LAN and verify `/actuator/health` returns 404.

On an established cluster, preserve the currently promoted image when updating manifests. Set the image in the rendered configuration to the promoted digest before applying the Deployment again.

## Handle secrets on Rocky

Use [nsecret](tools/nsecret/README.md) to store and inject Compose and Kubernetes secrets. Install it on Rocky with `install -D -m 0755 tools/nsecret/nsecret.py ~/.local/bin/nsecret` from this checkout. Enter values and the master passphrase only at the hidden prompts in your own terminal.

## Bootstrap CI on Rocky

Install the Compose tree and the credential script while logged into Rocky. The first commands assume a fresh installation.

```sh
sudo install -d -o "$(id -un)" -g "$(id -gn)" -m 0750 /opt/nahuatl-ci
cp -r docker /opt/nahuatl-ci/
install -D -m 0750 scripts/provision-staging-credentials.sh \
  /opt/nahuatl-ci/scripts/provision-staging-credentials.sh
cd /opt/nahuatl-ci/docker
umask 077
cp .env.example .env
```

Fill in `.env` with unique Jenkins passwords and a Docker Hub write token. Use a temporary placeholder for `STAGING_CI_READER_TOKEN` until Jenkins creates the user. Check the runner version and Linux x64 checksum against the repo's runner setup instructions.

```sh
docker compose up -d --build jenkins-controller jenkins-dind github-dind
```

Access Jenkins through the SSH tunnel in the [runbook](JENKINS-SHUTDOWN-AND-NEXT-DAY-STARTUP.md). Generate API tokens for `gha-ci`, `gha-staging`, and `staging-artifact-reader`. Put the reader's token in `STAGING_CI_READER_TOKEN` and recreate the controller with `docker compose up -d jenkins-controller`. Set the GitHub Actions CI and staging secrets to their respective user and token pairs. Keep `STAGING_JENKINS_URL=http://jenkins-controller:8080`. For a fresh Jenkins home, set the CI job's next build number to 31 in the Jenkins Script Console:

```groovy
Jenkins.get().getItemByFullName('identity-service-ci').updateNextBuildNumber(31)
```

Set `JENKINS_AGENT_SECRET` in `.env` for the CI agent and `JENKINS_SECRET` in `.env.staging-agent` for the staging agent, using the inbound secrets displayed for those nodes. Allow the Docker networks used by the staging agent to reach TCP 6443 on Rocky.

```sh
docker compose up -d --build jenkins-agent jenkins-staging-agent
```

Replace the old GitHub runner registrations. Put a fresh `RUNNER_TOKEN` in `.env` for CI and another in `.env.staging-runner` for promotion. Keep both files private.

```sh
docker compose up -d --build github-runner github-staging-runner
```

When both runners are idle in GitHub, remove the registration tokens from the files and leave `.env.staging-runner` in place. Separate named volumes preserve the runner installs and registration state. For a fresh registration or an image-based runner upgrade, replace only the corresponding runner-install volume and supply a fresh registration token.

## Install host controls

From the checkout on Rocky, as the Docker-enabled user with passwordless sudo and a working K3s admin kubeconfig:

```sh
install -D -m 0755 host/.local/bin/nahuatl-ci ~/.local/bin/nahuatl-ci
install -D -m 0644 host/.local/share/nahuatl-ci/jenkins-api.py ~/.local/share/nahuatl-ci/jenkins-api.py
mkdir -p ~/.config/systemd/user
install -m 0644 units/nahuatl-staging-credentials.{service,timer} ~/.config/systemd/user/
loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable --now nahuatl-staging-credentials.timer
systemctl --user start nahuatl-staging-credentials.service
```

The timer creates a six-hour token scoped to the staging deployment and updates Jenkins hourly. See the [runbook](JENKINS-SHUTDOWN-AND-NEXT-DAY-STARTUP.md) for daily operations and recovery. The previous VM setup is archived in [legacy](legacy/README.md).
