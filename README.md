# Nahuatl corpus CI and staging

Rocky (`192.168.1.66`, plugged directly into the Telmex modem) runs Jenkins and the GitHub Actions runners in Docker Compose under `/opt/nahuatl-ci/docker`. K3s runs on the same host with Traefik disabled, ServiceLB enabled, and PostgreSQL storage under `/home/k3s-storage`. The Telmex modem forwards TCP 80 and 443 to Rocky. Kong serves `POST https://nahuatl-api.duckdns.org/api/v1/users` using a Let's Encrypt certificate. Jenkins listens on Rocky's loopback interface and the staging agent reaches the private K3s API at `host.docker.internal:6443`, so it does not depend on the LAN address.

## Set up the hostname on Rocky

Register `nahuatl-api` in DuckDNS. On the router, forward TCP 80 and 443 to Rocky. Allow those ports through Rocky's firewall and keep the Jenkins and Kubernetes API ports private. Keep port 80 reachable for certificate renewal.

From this checkout on Rocky, install the updater and its user timer:

```sh
install -D -m 0755 host/.local/bin/duckdns-update ~/.local/bin/duckdns-update
install -d -m 0700 ~/.config/duckdns
install -d ~/.config/systemd/user
install -m 0644 host/.config/systemd/user/duckdns-update.{service,timer} ~/.config/systemd/user/
```

In your own terminal, store the DuckDNS token and inject it as described in [k8s/secrets/README.md](k8s/secrets/README.md). Then enable the timer and run the updater once:

```sh
loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable --now duckdns-update.timer
systemctl --user start duckdns-update.service
journalctl --user -u duckdns-update.service -n 10
```

Confirm the updater logs `OK` and `nahuatl-api.duckdns.org` resolves to the router's public IPv4 address.

## Build or update the staging cluster

From this checkout on Rocky, with K3s and Helm installed and ServiceLB enabled:

```sh
kubectl apply -f k8s/manifests/00-namespaces.yaml
helm repo add kong https://charts.konghq.com
helm repo add jetstack https://charts.jetstack.io
helm repo update
helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
  -f k8s/helm/cert-manager-values.yaml --wait
helm upgrade --install kong kong/ingress -n kong -f k8s/helm/kong-values.yaml --wait
```

After cert-manager and its CRDs are ready, apply the issuers separately from the main Kustomize tree:

```sh
kubectl apply -f k8s/manifests/cert-manager/
kubectl wait --for=condition=Ready clusterissuer/letsencrypt-staging clusterissuer/letsencrypt-prod --timeout=120s
```

On a new cluster, create the database and application Secrets using [k8s/secrets/README.md](k8s/secrets/README.md). On an established cluster, update the rendered Deployment image to the currently promoted digest before reapplying it.

```sh
kubectl apply -k k8s/manifests
kubectl -n identity-staging rollout status deploy/identity-service
kubectl -n identity-staging wait --for=condition=Ready certificate/identity-api-tls --timeout=5m
```

To test issuance first, temporarily set the application Ingress issuer annotation to `letsencrypt-staging` before applying the manifests. After the staging certificate is ready, restore `letsencrypt-prod` and apply again. Use the production certificate for system-CA HTTPS checks. The issuer creates a separate HTTP-only Ingress for `/.well-known/acme-challenge/`, so the API route's HTTPS redirect leaves ACME validation reachable.

On the existing Rocky deployment, remove the retired resources after the new manifests are applied:

```sh
kubectl -n kong delete networkpolicy kong-proxy-from-cloudflared --ignore-not-found
kubectl delete namespace cloudflared --ignore-not-found
```

From outside the LAN:

```sh
curl -si -H 'Content-Type: application/vnd.api+json' \
  -H 'Accept: application/vnd.api+json' --data '{}' \
  https://nahuatl-api.duckdns.org/api/v1/users
```

Expect HTTP 400 with `INVALID_DOCUMENT`. Repeat over HTTP and expect 301. Verify that `/actuator/health` over HTTPS returns 404. Kong limits registration to five requests per minute per client IP. Verify from two external source IPs that each has a separate rate-limit budget.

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

## Database backups

Each staging namespace has a `postgres-backup` CronJob (03:00 America/Mexico_City). It writes a
`pg_dump` custom-format file (readable by root only, timestamp in UTC) to
`/home/k3s-backups/<namespace>/` on the node, checks that the file
can be listed by `pg_restore`, and deletes dumps older than 7 days.

Run one now and check it:

```sh
kubectl -n recording-staging create job --from=cronjob/postgres-backup backup-manual-$(date +%s)
ls -l /home/k3s-backups/recording-staging/
```

Restore into the running database (stop the service first so nothing writes meanwhile):

```sh
kubectl -n recording-staging scale deploy/recording-service --replicas=0
kubectl -n recording-staging exec -i postgres-0 -- sh -c 'pg_restore --clean --if-exists -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
  < /home/k3s-backups/recording-staging/recording-<stamp>.dump
kubectl -n recording-staging scale deploy/recording-service --replicas=1
```

## Platform namespaces

`k8s/manifests/platform-namespaces.yaml` creates `observability`, `kafka`, `storage`, `corpus` and
`localstack`, each with a memory `ResourceQuota` and a `LimitRange`, so the platform pieces cannot
take memory from the application services.

## Logs (phase 1a)

Fluent Bit runs on both K3s nodes and ships CRI container logs to OpenSearch and Loki.
It enriches logs with Kubernetes metadata, filters health probes, and skips logs from
`observability` to prevent feedback loops. OpenSearch, Dashboards, Loki, Grafana and the
setup Job run on Rocky2. OpenSearch uses a 15 GiB `local-path` PVC and Loki uses 5 GiB.
Grafana's data source and dashboard are provisioned from the checkout. Grafana UI edits
and preferences are ephemeral. OpenSearch ISM deletes daily indices after 14 days and
the Loki compactor expires entries after 14 days.

On Rocky2, set `vm.max_map_count=262144` before installation. On Rocky, ensure Helm,
OpenSSL, and `htpasswd` (from `httpd-tools`) are available and the `observability`
namespace and quota already exist. Run this from the checkout on Rocky:

```sh
scripts/install-observability.sh
```

The installer generates passwords and the private OpenSearch CA and node key on Rocky
and stores the credentials and node key in Kubernetes Secrets. Back up those Secrets
with the data volumes. The node certificate is valid for five years. Replace the
certificate and update the client trust before it expires. Keep the CA and node TLS
Secrets together if restoring a backup. Rerun the installer to recreate the setup Job
and refresh the index template, retention policy and saved objects. The installer
uses the five pinned charts below. You can render them locally with
`scripts/install-observability.sh --render` using Helm and access to the chart repos.

| Chart | Version |
|---|---|
| opensearch-project/opensearch | 3.11.0 |
| opensearch-project/opensearch-dashboards | 3.10.0 |
| grafana/loki | 7.6.0 |
| grafana-community/grafana | 15.0.0 |
| fluent/fluent-bit | 0.59.0 |

From the laptop, run `scripts/observability-tunnel.sh` and keep it open while using
Dashboards at `http://localhost:5601` and Grafana at `http://localhost:3000`.
Both UI usernames are `admin`. To read each password yourself, type the corresponding
command in your own terminal on Rocky:

```sh
sudo -n /usr/local/bin/k3s kubectl -n observability get secret observability-opensearch-admin -o jsonpath='{.data.password}' | base64 -d
sudo -n /usr/local/bin/k3s kubectl -n observability get secret observability-grafana-admin -o jsonpath='{.data.password}' | base64 -d
```

In Dashboards, open the Global tenant for the `logs-*` data view, saved searches and
error dashboard. Replace `REPLACE_WITH_REQUEST_ID` in the request search. In Grafana,
open **Registros de servicios**, select a service, and enter the request ID in
**Identificador de petición**.

Run `scripts/uninstall-observability.sh` on Rocky to remove the workloads and their
manifests. It keeps the namespace, quota, and credential Secrets. It asks separately
whether to delete the data PVCs.

## Events on Kafka (phase 3a and 3c)

Wait until after the demo to deploy the Kafka-capable service images and the
phase 3 wiring. Start with `IDENTITY_KAFKA_ENABLED=false`,
`RECORDING_KAFKA_ENABLED=false`, and `REVIEW_SOURCE=feed`. The HTTP feed and its token remain in place.

On Rocky, with phase 2 Kafka running, provision the local copies of each
Strimzi user's SCRAM password and the public cluster CA:

```sh
scripts/provision-kafka-client.sh identity-service
scripts/provision-kafka-client.sh recording-service
scripts/provision-kafka-client.sh review-service
```

Repeat provisioning and restart affected deployments when their credentials
change. Before switching sources, check that both services are healthy and
that review still reads the HTTP feed through the updated NetworkPolicies.

1. Set `RECORDING_KAFKA_ENABLED=true` on the recording Deployment. The relay
   publishes historical outbox rows and new events to `recording.contributions`.
2. Wait for the publisher backlog to reach zero and confirm history in Kafka
   UI. The query below counts the remaining unpublished rows. The review
   consumer group only starts advancing once review switches to Kafka.

   ```sh
   sudo -n /usr/local/bin/k3s kubectl -n recording-staging exec postgres-0 -- \
     sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT count(*) FROM recording_service.outbox WHERE published_at IS NULL"'
   ```

3. Set `REVIEW_SOURCE=kafka` on the review Deployment. Confirm group `review`
   catches up to zero lag, then send a contribution and verify it appears in
   the specialist app. Existing projections deduplicate replay by event ID.
4. Watch lag, failed batches, and projection freshness for a week before
   removing the HTTP feed in a separate release.

To roll back the consumer, set `REVIEW_SOURCE=feed` and wait for its rollout.
The HTTP cursor resumes where it left off, and events already handled from
Kafka are deduplicated. Leave the relay enabled if you want Kafka history to
continue accumulating during rollback.

### Identity snapshots (phase 3c)

Pause account creates and updates during the identity rollout, including bootstrap
jobs. The migration backfills existing accounts and only the Kafka-capable image
writes new changes to its outbox. Use the approved live image reference for the
rollout. Once the new identity version is healthy, resume account writes and set
`IDENTITY_KAFKA_ENABLED=true` independently of the review cutover. Wait for
the unpublished count in `identity_service.outbox` to reach zero and verify a
role update in Kafka UI on the compacted `identity.users` topic. Each user key
carries a complete snapshot. To pause the publisher, set
`IDENTITY_KAFKA_ENABLED=false`. Account writes will continue to queue.
