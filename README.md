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

Losing rocky2 (where corpus, goals, notifications, Kafka and S3 live) is covered in
[RUNBOOK-ROCKY2.md](RUNBOOK-ROCKY2.md).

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

### Logs through Kafka (phase 7a)

Fluent Bit no longer writes the stores. It sends every line to the Kafka topic
`logs.raw` (6 partitions, 24 h retention, lz4), and two Vector 0.64 Deployments on
Rocky read it, each with its own consumer group:

| Deployment | Kafka user and group | Writes |
|---|---|---|
| `logs-to-loki` | `logs-to-loki` | Loki, labels `namespace`, `app`, `node` |
| `logs-to-opensearch` | `logs-to-opensearch` | OpenSearch `logs-%Y.%m.%d` as `fluent_bit` |

If a store is down, its forwarder stops committing offsets and its lines wait in
Kafka for up to 24 hours. The other store is not affected. Both forwarders use
end-to-end acknowledgements. Each OpenSearch `_id` is a hash of the line, so a replay
does not duplicate documents. To replay a store, stop its forwarder, reset its group
to the earliest offset of `logs.raw`, and start it again.

The three log users log in with client certificates on the `mtls` listener (TCP
9094). librdkafka, the Kafka client in Fluent Bit and Vector, fails SCRAM-SHA-512
against this broker. Strimzi issues and renews the certificates.
`scripts/provision-kafka-client.sh` copies them into `kafka-<user>` Secrets in
`observability`. Copy them again after Strimzi renews a certificate. Only those three
pods may reach 9094, and they cannot reach 9093.

The OpenSearch forwarder reads its password from a mounted file through Vector's
`directory` secrets backend. OpenSearch rejected the same password when Vector read it
from an environment variable. MongoDB's `attr.error` is indexed as text under
`event.attr.error_text`, because its type used to change from one daily index to the
next.

The observability installer copies the certificates and starts the forwarders before
Fluent Bit, so the Kafka cluster, topic and users must exist first. The consumer
groups are exported as `kafka_consumergroup_lag{consumergroup=~"logs-to-.*"}`.

### OpenSearch and log pipeline metrics (phase 7b)

- **OpenSearch exporter.** `opensearch-exporter` (prometheus-community
  elasticsearch-exporter, in `observability`) logs in as `metrics_reader`. That user may
  only read cluster health and node stats (role `metrics_reader`, `cluster_monitor`); it
  gets 403 on log indices. Its password is in Secret `observability-metrics-reader`.
- **Forwarder metrics.** Both Vector forwarders export their own counters on port
  9598 (sent, discarded and errored events).
- **Dashboard.** Grafana → Platform metrics → "Log pipeline and OpenSearch".
- **Alerts** (group `logs`): `OpenSearchMetricsDown`, `OpenSearchNotGreen` (10 min),
  `OpenSearchDiskAbove80Percent`, `OpenSearchWriteRejections`, `LogsDropped` (a store
  rejected documents, for example a mapping conflict) and `LogsConsumerLagHigh` (more
  than 2000 lines behind for 15 min).
- **Managing OpenSearch users.** `plugins.security.restapi.roles_enabled: [all_access]`
  lets the `admin` user call the security REST API (`_plugins/_security/api/...`). The
  bootstrap Secret `observability-opensearch-security` is only read when the security
  index is created; a user added through the API must also be added to that Secret.

### Splunk Free study (phase 7c)

Splunk Free 10.6 runs in namespace `splunk` on rocky2, fed from `logs.raw` by a third
Vector forwarder, `logs-to-splunk` (Kafka user and group `logs-to-splunk`). Fluent Bit
and the other two forwarders were not changed. The owner accepted the Splunk General
Terms and licence for this study on 2026-12-19.

- **Volume.** Lines from the `kafka` namespace (the broker's own logs, about two thirds of
  all lines) are not sent, to stay under the Free licence's 500 MB a day.
- **No login.** The Free licence has no authentication: whoever reaches the web UI is
  admin. The pod accepts only HEC (8088, TLS with a private CA) from `logs-to-splunk`,
  and has no egress except DNS. The UI is opened only through a port-forward:

  ```sh
  ssh -L 18000:localhost:18000 rocky \
    'sudo -n /usr/local/bin/k3s kubectl -n splunk port-forward pod/splunk-0 18000:8000'
  # then open http://localhost:18000 on this machine
  ```
- **Secrets** (`scripts/provision-splunk-secrets.sh`): `splunk-admin` (the password the
  image requires at first start), `splunk-hec` (token) and `splunk-hec-tls` (HEC
  certificate; the CA key is discarded after signing). The forwarder gets the token and
  CA in `observability/splunk-hec`.
- **Stop when not studying** (it uses up to 3 GiB on rocky2). The forwarder's offset
  waits in Kafka for 24 h:

  ```sh
  sudo -n /usr/local/bin/k3s kubectl -n observability scale deployment/logs-to-splunk --replicas=0
  sudo -n /usr/local/bin/k3s kubectl -n splunk scale statefulset/splunk --replicas=0
  ```
  Start again with `--replicas=1`, Splunk first.
- **Install:** `scripts/install-splunk.sh` (Secrets, Kafka client certificate, Splunk, then
  the forwarder).
- **Comparison:** the same three searches in SPL, LogQL and PPL, their matching counts and
  the differences are in `k8s/manifests/splunk/SEARCHES.md`.

### Structured logs and request IDs (phase 1b)

Apply the phase 1b service, Kong and Fluent Bit changes after the **16 December
demo** and set `LOG_ENVIRONMENT=staging` in the service deployments. The route-scoped Kong plugins forward or generate `X-Request-Id` and echo
the service's validated ID. Spring services and the audio cleaner emit that ID
in their JSON logs as `request.id`. Fluent Bit promotes it to `request_id` in both
stores. Kong's JSON access line includes the same ID and response status.

- In OpenSearch Dashboards, open **Discover** with `logs-*` and search
  `request_id:"REPLACE_WITH_REQUEST_ID"`.
- In Grafana Explore, select Loki and use
  `{namespace=~".+"} | json | request_id="REPLACE_WITH_REQUEST_ID"`.

Copy the ID from the response header and choose a time range that covers the
request. Upgrade Kong with `k8s/helm/kong-values.yaml`, apply the existing ingress
manifests and their plugins, and upgrade Fluent Bit with
`k8s/helm/fluent-bit-values.yaml` using the phase 1a install procedure.

## Kafka (phase 2)

Rocky2 runs Strimzi 1.3.1, a single Kafka 4.3.2 KRaft broker/controller with a
20 GiB `local-path` volume, and Kafbat UI v1.5.1. Services use the TLS and
SCRAM-SHA-512 listener on TCP 9093. The log pipeline uses TLS with client certificates on
TCP 9094 (see *Logs through Kafka*). Strimzi creates the topic ACLs and user Secrets
in `kafka`. Application integration and Secret distribution start in phase 3.

On Rocky, with the `kafka` namespace and its quota already present, run:

```sh
scripts/install-kafka.sh
```

From the laptop, open `scripts/observability-tunnel.sh` and visit
`http://localhost:8080`. Kafbat is read-only. Log in as `admin`. To read the
generated password, run this command yourself in your terminal on Rocky:

```sh
sudo -n /usr/local/bin/k3s kubectl -n kafka get secret kafka-ui-login -o jsonpath='{.data.password}' | base64 -d
```

### Kafka lab

Run these commands from the checkout on Rocky:

1. Run `scripts/kafka-lab.sh produce 12` to send 12 keyed records to `lab.exercise`.
2. Run `scripts/kafka-lab.sh consume lab-demo`. The output shows each record's
   partition, offset, key, and value. A new group starts at the earliest retained
   offset. Press Ctrl-C to stop.
3. Run `scripts/kafka-lab.sh groups` to see committed and latest offsets and lag
   for groups starting with `lab-`. Restarting the same group resumes at its
   committed offsets.
4. Start `scripts/kafka-lab.sh consume lab-demo` in two terminals. Use a third
   terminal to run `scripts/kafka-lab.sh groups` and check how consumer IDs split
   the three partitions after the rebalance. Run `scripts/kafka-lab.sh produce 12`
   in that terminal to see both consumers receive records. Stop one consumer
   with Ctrl-C and run `groups` again to see the other take over its partitions.

### Logs and removal

In OpenSearch Dashboards Discover, select `logs-*` and filter for
`namespace: kafka`. In Grafana Explore, select Loki and query `{namespace="kafka"}`.

Run `scripts/uninstall-kafka.sh` on Rocky to remove the Kafka workloads and
resources. It keeps the namespace and quota, retains the Kafka UI login Secret,
and prompts before deleting the Kafka PVC. Back up the cluster and its credentials
before removal if you need a recoverable copy.

## Object storage (phase 4.0)

SeaweedFS `4.57` (official chart `4.57.0`) runs one master, one volume server,
and one filer with the S3 gateway on Rocky2. The three `local-path` PVCs hold
master metadata (1 GiB), filer metadata (5 GiB), and audio data (100 GiB).
Replication `000` keeps one primary copy. Rocky holds the nightly mirror.
Recording-service continues using its filesystem volume in this phase.

On Rocky, with the `storage` namespace and quota in place, confirm
`/home/k3s-backups/storage` exists as a root-owned directory with mode 0700
and the existing SELinux `container_file_t` rule applies. Install from the
checkout:

```sh
scripts/install-storage.sh
```

The setup Job creates `recordings`, `cleaned`, and `corpus-releases`, enables
and checks S3 versioning on `recordings`, and tests the identity grants.
The endpoint is `http://storage-filer.storage.svc:8333` inside the cluster.
Use the laptop's `scripts/observability-tunnel.sh` to open the filer UI at
`http://localhost:8888`.

| Identity | Read and list | Write |
|---|---|---|
| `recording-service` | `recordings` | `recordings` |
| `audio-cleaning` | `recordings`, `cleaned` | `cleaned` |
| `corpus-export` | All three buckets | `corpus-releases` |
| `backup` | All three buckets | None |
| `admin` | All three buckets | All three buckets and bucket administration |

The setup Job is the only client that uses `admin`. The server generates
each key pair and stores it in a Secret named `s3-<identity>`. To read a pair
yourself, run the following in a private terminal on Rocky and choose the
Secret for the operation:

```sh
sudo -n /usr/local/bin/k3s kubectl -n storage get secret s3-recording-service -o jsonpath='{.data.accessKey}' | base64 -d
sudo -n /usr/local/bin/k3s kubectl -n storage get secret s3-recording-service -o jsonpath='{.data.secretKey}' | base64 -d
```

### Backup and restore

At 03:30 America/Mexico_City, `s3-backup` runs `rclone sync` on Rocky and logs
object counts and byte totals. The destination is
`/home/k3s-backups/storage/<bucket>`. The mirror contains the current
objects and follows source deletions. Historical versions remain in the
primary `recordings` bucket.

To restore `recordings`, start a loopback S3 port-forward in a terminal on
Rocky:

```sh
sudo -n /usr/local/bin/k3s kubectl -n storage port-forward svc/storage-filer 8333:8333
```

In a second private shell with AWS CLI and read access to the backup directory,
run the commands below. Replace `path/to/audio.wav` with the object key.
Use the corresponding bucket writer Secret for `cleaned` or `corpus-releases`.
Run either the single-object or the whole-bucket copy. The recursive copy
preserves additional objects already on the server.

```sh
(
  set +x
  set -euo pipefail
  k() { sudo -n /usr/local/bin/k3s kubectl -n storage "$@"; }
  AWS_ACCESS_KEY_ID=$(k get secret s3-recording-service -o jsonpath='{.data.accessKey}' | base64 -d)
  AWS_SECRET_ACCESS_KEY=$(k get secret s3-recording-service -o jsonpath='{.data.secretKey}' | base64 -d)
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION=us-east-1
  # One object
  aws --endpoint-url http://127.0.0.1:8333 s3 cp \
    /home/k3s-backups/storage/recordings/path/to/audio.wav s3://recordings/path/to/audio.wav
  # Or the entire bucket
  aws --endpoint-url http://127.0.0.1:8333 s3 cp --recursive \
    /home/k3s-backups/storage/recordings/ s3://recordings/
)
```

For a rollback or removal, run `scripts/uninstall-storage.sh` on Rocky. It
retains the namespace, quota, credentials, and backup directory. Type
`DELETE` only if the primary PVCs and their audio can be discarded.

## Corpus database (phase 4.1)

MongoDB `8.0.40` runs on Rocky2 as a single-member replica set named `rs0`,
with a 10 GiB `local-path` PVC and a 256 MiB WiredTiger cache. The internal
member address is `mongodb-0.mongodb.corpus.svc.cluster.local:27017`.
The ClusterIP client endpoint is `mongodb-client.corpus.svc:27017`.

On Rocky, create `/home/k3s-backups/corpus` as a root-owned mode 0700
directory with the `container_file_t` policy for the backup tree. With the
`corpus` namespace and quota already in place, run:

```sh
scripts/install-corpus-db.sh
```

The official image creates the first root user on a loopback-only temporary
server when the PVC is empty. The init Job authenticates with that user,
initiates `rs0`, waits for PRIMARY, and creates the scoped users. Reinstalling
preserves existing credentials.

| User | Authentication database | Role | Secret |
|---|---|---|---|
| `corpus-admin` | `admin` | `root`, for bootstrap and recovery | `mongodb-admin` |
| `corpus-service` | `corpus` | `readWrite` on `corpus` | `mongodb-corpus-service` |
| `corpus-backup` | `admin` | `backup` | `mongodb-backup` |

Open `scripts/observability-tunnel.sh` from the laptop. Use the scoped
`corpus-service` user for inspection. Read its password yourself in a
private terminal on Rocky:

```sh
sudo -n /usr/local/bin/k3s kubectl -n corpus get secret mongodb-corpus-service -o jsonpath='{.data.password}' | base64 -d
```

Connect with `mongosh` and enter the password at the hidden prompt:

```sh
mongosh 'mongodb://127.0.0.1:27017/corpus?directConnection=true&authSource=corpus' --username corpus-service
```

In Compass, use the same URI and set the username and password in the
authentication fields. Direct connection keeps the client on the tunnel
when the replica set advertises its cluster-only member address.

### Corpus backups and restore

At 03:15 America/Mexico_City, the CronJob writes a compressed archive of
the `corpus` database on Rocky under `/home/k3s-backups/corpus`. It checks
the gzip stream and runs `mongorestore --dryRun` before publishing the file,
then removes archives older than seven days. Archive timestamps are UTC.
This is a logical database dump without an oplog or account definitions.

To restore, ensure the destination is initialized and pause corpus writers.
On Rocky, open a loopback forward with
`sudo -n /usr/local/bin/k3s kubectl -n corpus port-forward svc/mongodb-client 27017:27017`.
In a separate shell with read access to the archive, choose the file and
run the following. Use the password in `mongodb-admin` at the hidden prompt.
`--drop` replaces collections included in the archive.

```sh
mongorestore --uri 'mongodb://127.0.0.1:27017/?directConnection=true' --username corpus-admin \
  --authenticationDatabase admin --drop --stopOnError --nsInclude 'corpus.*' \
  --archive=/home/k3s-backups/corpus/corpus-REPLACE_WITH_TIMESTAMP.archive.gz --gzip
```

Run `scripts/uninstall-corpus-db.sh` on Rocky to stop and remove the
workloads. It preserves the namespace, quota, Secrets, and backup directory.
It removes the primary PVC only when you type `DELETE`.

## LocalStack (phase 6)

AWS emulator for the Python Lambdas (`send-push`, `export-corpus`, `admin-summary`). Free **Hobby** licence
(non-commercial): Lambda, SQS, EventBridge + Scheduler, SES, CloudWatch Logs, IAM and S3 are all included.

### Where it runs and why

LocalStack's Kubernetes Lambda executor is an Enterprise feature, so LocalStack runs **outside K3s**, as a
Podman container on **rocky2**, managed by systemd (quadlets in `host/rocky2/etc/containers/systemd/`). It
starts each Lambda as another Podman container through `/run/podman/podman.sock`.

- LocalStack publishes only on `127.0.0.1:4566`: Podman's published ports bypass firewalld.
- `localstack-proxy` (socat, host network) listens on `192.168.1.20:4566`, so firewalld applies: rocky-1
  (rich rule) and pods (trusted `10.42.0.0/16`) only. Your laptop cannot reach it.
- In the cluster it is `http://localstack.lambdas.svc.cluster.local:4566` (Service without selector +
  EndpointSlice, `k8s/manifests/lambdas/localstack-service.yaml`).
- Lambda containers sit on the Podman bridge `10.88.0.0/16`, which is in rocky2's trusted firewalld zone, and
  resolve cluster names through CoreDNS (`LAMBDA_DOCKER_DNS=10.43.0.10`). Namespaces with default-deny admit
  them explicitly, e.g. `filer-s3-from-lambdas` (S3 on 8333) in `k8s/manifests/lambdas/storage-networkpolicy.yaml`.
- `flannel-udp-checksum.service` turns off TX checksum offload on `flannel.1` on rocky2: without it, NAT-ed
  UDP across VXLAN (the Lambdas' DNS queries) never gets its replies. TCP was unaffected.
- Lambdas cannot use the host network (LocalStack refuses to start their execution environment).

### Install or update

1. The auth token, once: create the account (Hobby plan), then in the secrets pane:
   `ssh -t rocky '~/.local/bin/nsecret add LOCALSTACK_AUTH_TOKEN && ~/.local/bin/nsecret inject
   LOCALSTACK_AUTH_TOKEN --k8s-secret lambdas/localstack-auth --key LOCALSTACK_AUTH_TOKEN'`
   (the `lambdas` namespace must exist: `kubectl apply -f k8s/manifests/lambdas/namespace.yaml`).
2. Images: rocky2's internet is slow and Docker Hub pulls stall. On the laptop:
   `docker pull IMAGE && docker save IMAGE | ssh rocky2 'sudo podman load'` for
   `docker.io/localstack/localstack:latest`, `docker.io/alpine/socat:1.8.0.3`, `public.ecr.aws/lambda/python:3.13`.
3. `scripts/install-localstack.sh` from the laptop checkout. It copies the token from the Secret into
   `/etc/localstack/auth.env` (root, 600) without printing it, installs the units and firewall rules, restarts
   LocalStack and applies the namespace, Service and NetworkPolicy.

### Check it

```sh
ssh rocky2 'systemctl is-active localstack localstack-proxy flannel-udp-checksum'
ssh rocky2 'curl -s 127.0.0.1:4566/_localstack/info'      # edition, is_license_activated
ssh rocky2 'sudo podman exec localstack awslocal lambda list-functions'
ssh rocky2 'curl -s 127.0.0.1:4566/_aws/ses'               # emails "sent" through SES
```

Data persists in `/var/lib/localstack` (`PERSISTENCE=1`). Logs: `journalctl -u localstack` on rocky2.

## Metrics (phase 7)

`scripts/install-metrics.sh` installs kube-prometheus-stack **96.2.2** into
`monitoring` and adds a datasource and three dashboards to the existing Grafana.
It expects phase 1a Grafana, the corpus MongoDB, and the existing Rocky/rocky2
network layout. `scripts/install-metrics.sh --render` renders both releases
with the caller's Helm for local inspection. The install waits for Prometheus,
Alertmanager, Grafana, and both standalone exporters. Grafana's upgrade affects
the observability namespace.

Prometheus has an 896 MiB memory limit and a 5 GiB local-path claim. Retention
is capped at 15 days or 4 GiB. The monitoring quota is 1.5 GiB of memory limits.
Alertmanager keeps notifications in its UI with an empty receiver.
MongoDB's exporter has a separate 96 MiB limit in `corpus`. The provisioning
script generates the monitor credentials on Rocky. A one-off job creates
the `clusterMonitor` user on an existing replica set. The regular MongoDB
initialization script also creates it when that job next runs.

Node-exporter runs once per node, tolerates the rocky2 taint, shares the host
PID namespace, and reads host `/proc`, `/sys`, and the root filesystem through
read-only mounts. It uses host-to-container mount propagation for filesystem
metrics and runs without a privileged container or host networking. The other
monitoring workloads are scheduled on rocky2.

### Targets

| Target | How it is scraped |
| --- | --- |
| Kubernetes API, kubelet and cAdvisor | Chart monitors use ClusterIP API discovery and authenticated kubelet HTTPS on 10250. The chart skips kubelet certificate verification for the node endpoints. |
| Nodes and workload state | Node-exporter and kube-state-metrics monitors from the chart. |
| MongoDB | Percona MongoDB exporter on 9216 with the read-only cluster monitoring account. |
| SeaweedFS | PodMonitor reads the existing named `metrics` ports on master, volume, and filer. The chart's monitoring switch creates monitor objects, while the component metrics ports are set separately. Check the rendered 4.57.0 port names and ports if none appear in Targets. |
| LocalStack | Blackbox HTTP probe of `localstack.lambdas.svc:4566/_localstack/health`. It measures endpoint availability. |

This K3s layout uses SQLite and embeds the scheduler and controller-manager.
Dedicated etcd, scheduler, controller-manager, and kube-proxy targets are
disabled. OpenSearch is omitted because it needs a separate metrics plugin
or exporter. PVC alerts depend on the kubelet exposing volume statistics for
the provisioner. Node filesystem metrics still cover the local storage mount.

### Alerts and UI

- Kong 5xx responses above 5% for 10 minutes.
- Rising Kafka lag for 5 minutes in `review`, `corpus`, `goals`, or `notifier`.
- Node filesystem or PVC usage above 80% for 5 minutes.
- PostgreSQL, MongoDB, or S3 backup CronJob without a success in 26 hours.
- More than three container restarts per pod in 30 minutes.
- LocalStack probe failure for 5 minutes.

Run `scripts/observability-tunnel.sh` and open Prometheus at
`http://localhost:9090`, Alertmanager at `http://localhost:9093`, and Grafana
at `http://localhost:3000`. In Prometheus, use **Status → Targets** and **Alerts**
to check collection and rule evaluation. The dashboards live under **Platform
metrics** in Grafana and use its cluster-local Prometheus datasource.

### After the demo

Apply these files individually after the demo. The base metrics installer
leaves them for that maintenance window.

- **Kafka**. Apply `k8s/manifests/monitoring/after-demo/kafka-metrics.yaml`, then
  merge `kafka-rolling-patch.yaml` into the existing Kafka CR with
  `kubectl -n kafka patch kafka platform --type=merge --patch-file k8s/manifests/monitoring/after-demo/kafka-rolling-patch.yaml`.
  Strimzi 1.3 starts a Kafka Exporter Deployment for lag and enables the JVM
  exporter on 9404. The JMX configuration change rolls the single broker and
  interrupts Kafka during the rollout.
- **Kong**. Upgrade the existing Kong release using its current chart and
  `k8s/helm/kong-values.yaml` plus `k8s/helm/kong-metrics-after-demo-values.yaml`.
  Opening the internal status listener can roll the gateway. Apply
  `k8s/manifests/monitoring/after-demo/kong-metrics.yaml` for the global plugin,
  private scrape Service, and port 8100 policy. These metrics activate the
  5xx alert.
- **Spring Boot**. Apply `k8s/manifests/monitoring/after-demo/spring-boot-metrics.yaml`
  once the services include `io.micrometer:micrometer-registry-prometheus`,
  expose `prometheus` in `management.endpoints.web.exposure.include`, and allow
  the scraper to reach `/actuator/prometheus` in their security configuration.
  The dedicated Services have no public route, and the policies scope the
  added ingress to Prometheus. Enabling the endpoints requires a separate
  application release.

`scripts/uninstall-metrics.sh` removes the base stack and Grafana overlay and
preserves the namespace, Prometheus claim, and MongoDB monitor credentials.
The deferred platform changes have their own rollback window.

References: [kube-prometheus-stack 96.2.2](https://github.com/prometheus-community/helm-charts/releases/tag/kube-prometheus-stack-96.2.2),
[Strimzi 1.3 metrics example](https://github.com/strimzi/strimzi-kafka-operator/blob/1.3.0/examples/metrics/kafka-metrics.yaml),
[Kong metrics](https://developer.konghq.com/plugins/prometheus/), and
[Percona MongoDB exporter](https://github.com/percona/mongodb_exporter).

## Events on Kafka (phase 3a and 3c)

identity, recording and review exchange events through Kafka: recording publishes its outbox to
`recording.contributions`, and review consumes it as group `review`. Kafka is review's only source:
the HTTP feed (`/internal/v1/events` and the `recording-feed` token) was retired in phase 6a.

On Rocky, with Kafka running, provision each Strimzi user's SCRAM password and the cluster CA:

```sh
scripts/provision-kafka-client.sh identity-service
scripts/provision-kafka-client.sh recording-service
scripts/provision-kafka-client.sh review-service
```

Repeat provisioning and restart affected deployments when their credentials change. Unpublished
outbox rows, if any:

```sh
sudo -n /usr/local/bin/k3s kubectl -n recording-staging exec postgres-0 -- \
  sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "SELECT count(*) FROM recording_service.outbox WHERE published_at IS NULL"'
```

Projections deduplicate replays by event ID, so resetting group `review` to an earlier offset is safe.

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

## Audio in object storage (phase 4.0b)

After the demo, use the approved recording-service image for this phase.
The checked-in Deployment still selects `filesystem` and keeps its current
image reference. The migration Job is applied manually.

1. Quiesce recording writes and dump the database. Keep writes paused (for
   example, scale recording-service to zero) until migration and cutover finish.

   ```sh
   umask 077
   kubectl -n recording-staging exec postgres-0 -- sh -c \
     'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' > recording-pre-s3.dump
   pg_restore -l recording-pre-s3.dump >/dev/null
   ```

2. On Rocky, run `scripts/provision-s3-client.sh recording-service recording-staging`.
   Apply `k8s/manifests/recording-staging/networkpolicy.yaml`. Copy the migration
   manifest to a temporary file and replace `REPLACE_WITH_IMAGE` with the approved
   image for this phase, already loaded on Rocky. Apply that file and wait for
   `job/recording-audio-migration` to complete.

   ```sh
   kubectl -n recording-staging logs job/recording-audio-migration
   ```

3. Confirm `mismatched=0`, `missing_in_bucket=0`, and `errors=0` in the counts.
   The Job reads the PVC and database, validates the digest in each filename,
   and fills in missing S3 objects. Fix any discrepancies before switching.
   Delete the finished Job before applying its manifest again.
4. Set `RECORDING_AUDIO_BACKEND=s3` and mount the old PVC read-only in the
   Deployment. Roll out the approved image and resume writes. Record a take
   from the phone and play it in the specialist app. Confirm the nightly
   backup includes the bucket.
5. Keep the old volume read-only for two weeks. Before deleting it, detach it
   from the Deployment and remove its claim declaration from the deployment
   manifests used for future applies. Delete the claim after confirming the
   S3 copy and backup.

For rollback, pause writes with the application down. Use the same migration
Job with `--audio-migration=to-filesystem` and set both `readOnly` fields for
the recordings PVC to `false` in the temporary manifest. It restores all
database-referenced objects missing locally, verifying their SHA-256 first.
It never overwrites a conflicting local object. After a successful run, set
`RECORDING_AUDIO_BACKEND=filesystem`, restore the writable mount on the
Deployment, and bring recording-service back up. Keep S3 objects in place.

### corpus-service (phase 4.2)

Corpus runs on **Rocky2** (`tier=platform`), consumes the three platform Kafka
topics as group `corpus`, and projects reviewed recordings into MongoDB. Kong
serves the API at `https://nahuatl-api.duckdns.org/api/v1/corpus` using the
existing certificate for that hostname.

1. Finish the Kafka and corpus database setup above. Apply the KafkaUser for
   `corpus-service` and wait for Strimzi to create its Secret in `kafka`.
   Verify the database init Job completed and `mongodb-corpus-service` has a
   `uri` key. On the cluster administration host, provision the app's Kafka
   Secret with `scripts/provision-kafka-client.sh corpus-service`.
2. The image comes from Jenkins (see [Service pipelines](#service-pipelines)): the manifest
   pins the digest the last promotion rolled out.
3. Check the digest in `k8s/manifests/corpus/corpus-service.yaml`.
   From infrastructure, apply the policies before the workload and route.

   ```bash
   kubectl apply -f k8s/manifests/kafka/networkpolicy.yaml
   kubectl apply -f k8s/manifests/identity-staging/networkpolicy.yaml
   kubectl apply -f k8s/manifests/corpus/networkpolicy.yaml
   kubectl apply -f k8s/manifests/corpus/corpus-service.yaml
   kubectl -n corpus rollout status deployment/corpus-service
   kubectl apply -f k8s/manifests/corpus/ingress.yaml
   ```

4. Check placement with `kubectl -n corpus get pods -l app=corpus-service -o wide`.
   The unauthenticated public `GET /api/v1/corpus/stats` should return a
   JSON:API 401. With a specialist or admin token, check that stats and entries
   reflect the retained Kafka events. The initial counts can be zero while
   consumers catch up or when there are no eligible reviews.

### goals-service (phase 5a)

The goals service and its dedicated PostgreSQL StatefulSet run on **Rocky2**
(`tier=platform`). PostgreSQL follows the review-staging model with a separate
database, namespace and 10 GiB PVC so goals can be restarted and restored
independently. Kong serves the API under
`https://nahuatl-api.duckdns.org/api/v1/goals`.

1. Create `goals` using `k8s/manifests/goals/namespace.yaml`. Provision the
   `goals-db` Secret in that namespace with `username` and `password` keys through
   the existing secret tooling. Apply the platform topics and KafkaUser for
   `goals-service`, then run `scripts/provision-kafka-client.sh goals-service`.
2. Apply the Kafka and identity-staging NetworkPolicy changes and
   `k8s/manifests/goals/networkpolicy.yaml`. Apply
   `k8s/manifests/goals/postgres-statefulset.yaml` and wait for PostgreSQL readiness.
3. The image comes from Jenkins (see [Service pipelines](#service-pipelines)).
4. Apply `k8s/manifests/goals/goals-service.yaml` (it pins the promoted digest) and wait for `kubectl -n goals rollout status deploy/goals-service`.
   Apply `k8s/manifests/goals/ingress.yaml` after Kong is ready. Verify that
   an unauthenticated `GET /api/v1/goals/me` returns a JSON:API 401 and an
   active contributor or specialist can read their progress.
5. Publishing starts disabled. Enable `GOALS_KAFKA_PUBLISH_ENABLED` once
   notification-service is ready. Check lag for group `goals` and confirm
   a test reminder reaches the inbox without duplicating it on replay.

### notification-service (phase 5a)

The in-app inbox and its dedicated PostgreSQL StatefulSet run on **Rocky2**
(`tier=platform`). PostgreSQL follows the goals-service model with a separate
database, namespace, and 10 GiB PVC. Kong serves `/api/v1/notifications` and
`/api/v1/notification-preferences` on the existing public hostname.

1. Create `notifications` with `k8s/manifests/notifications/namespace.yaml`.
   Provision `notification-db` in that namespace with `username` and `password`
   keys using the existing secret tooling. Apply the Kafka topics and the
   `notification-service` KafkaUser, then run
   `scripts/provision-kafka-client.sh notification-service`. This helper extends
   the version from `platform/phase-5a-goals-wiring`. The consumer uses group
   `notifier` and reads `notifications.requested`.
2. Apply the Kafka and identity-staging NetworkPolicy changes and
   `k8s/manifests/notifications/networkpolicy.yaml`. Apply
   `k8s/manifests/notifications/postgres-statefulset.yaml` and check its readiness.
3. The image comes from Jenkins (see [Service pipelines](#service-pipelines)).
4. Apply `k8s/manifests/notifications/notification-service.yaml` (it pins the promoted digest), and wait for `kubectl -n notifications rollout status deploy/notification-service`.
   Apply `k8s/manifests/notifications/ingress.yaml` after Kong is ready.
5. Check that the public inbox returns JSON:API 401 without a token and that an
   authenticated user sees only their own inbox and preferences. Once the goals
   relay is enabled, verify that a test reminder arrives and replay leaves the
   unread count unchanged.

### Push notifications (phase 5b)

1. Provision `lambdas/fcm-service-account` with key `credentials.json` for
   Firebase project `nahuatl-corpus`. Provision `notifications/notifications-sqs`
   with keys `accessKey` and `secretKey` via the existing secret tooling.
   LocalStack accepts arbitrary nonempty SQS credentials. Keep both Secrets on the server.
2. From the lambdas checkout run `scripts/tf.sh apply`. It reads the Firebase
   credentials on the server and configures the `send-push` Lambda and the
   `notifications-delivery` SQS event source.
3. Deploy the updated notification-service image, ingress and NetworkPolicy.
   Set `NOTIFICATIONS_PUSH_ENABLED` to `true` in the notification deployment
   manifest and apply it when ready. Set it back to `false` to disable dispatch
   and the relay.
4. Build Android with the Firebase configuration for its application ID.
   Sign in on a test phone, allow notifications, and publish a test reminder for
   that account during its delivery hours. Confirm the inbox entry appears, the
   phone shows a notification, and tapping it opens the inbox. A correction
   request can test immediate delivery outside reminder hours.

## Kaggle dataset (publish-kaggle)

Nightly at 03:30 (America/Mexico_City) the `publish-kaggle` CronJob in `lambdas` uploads the newest
complete corpus release (`corpus-releases/{release}/` with its `manifest.json`) as a new version of a
**private** Kaggle dataset. Code and image: the lambdas repository, `publish_kaggle/`. It runs on rocky
(`tier=apps`), because rocky2 is internal-only.

- It does nothing when the release and file count equal `corpus-releases/kaggle/state.json`. That
  file is written only after Kaggle accepts an upload.
- A privacy gate checks every file before upload. Sex and age group are left out unless
  `INCLUDE_DEMOGRAPHICS` is `true` in ConfigMap `publish-kaggle`. That waits on the advisor, like
  the licence, the consent wording and the owning account.
- Network: DNS, the S3 gateway, and HTTPS outside the private ranges (NetworkPolicy cannot name
  hosts, and uploads also go to Google Cloud Storage).
- Alerts: `KagglePublishFailed` and `KagglePublishStale` (no successful run in 48 h). Both are
  silent while the CronJob is suspended.

Setup:

1. Build and import the image (no registry):
   `docker build -t publish-kaggle:<sha> publish_kaggle && docker save publish-kaggle:<sha> | ssh rocky 'sudo k3s ctr images import -'`,
   then set the tag in `k8s/manifests/lambdas/publish-kaggle.yaml`.
2. `scripts/provision-publish-kaggle.sh` copies the `corpus-export` S3 identity into `lambdas`.
3. The Kaggle token: on kaggle.com, Settings, API Tokens, "Generate" a named token (not the legacy
   key). In the secrets pane:
   `ssh -t rocky '~/.local/bin/nsecret add KAGGLE_API_TOKEN && ~/.local/bin/nsecret inject KAGGLE_API_TOKEN --k8s-secret lambdas/kaggle-api --key token'`.
   Revoke it on the same page if it leaks.
4. Set `KAGGLE_DATASET` (`owner/nahuatl-spanish-speech-tepetl`) in the ConfigMap, apply, and
   unsuspend: `kubectl -n lambdas patch cronjob publish-kaggle -p '{"spec":{"suspend":false}}'`.

## Admin web (admin-staging)

The corpus administration console: [admin-web](https://github.com/israel2403/admin-web)
(React, served by nginx) and [admin-api](https://github.com/israel2403/admin-api) (NestJS,
JSON:API). Both run on rocky (`tier=apps`) in the `admin-staging` namespace.

- **Login and data.** Every admin-api route except `GET /api/v1/admin/health` needs an identity
  access token with the `ADMIN` role (401 without one, 403 without the role). admin-web signs in
  through identity's `/api/v1/sessions`, which its nginx forwards to identity.
  - Data lives in PostgreSQL in the `admin-db` namespace (separate because `admin-staging`
    enforces Pod Security restricted and the backup uses hostPath). It is backed up nightly to
    `/home/k3s-backups/admin-db` and covered by the restore drill. Create its credentials with
    `scripts/provision-admin-db-secret.sh` (Secret `admin-db` in both namespaces).
  - admin-api reads `identity.users`, `recording.contributions` and `review.verdicts` as Kafka
    group `admin`, and publishes assignment changes to the compacted topic `admin.assignments`
    (KafkaUser `admin-api`; `scripts/provision-kafka-client.sh admin-api`).
- **First administrator.** `scripts/bootstrap-identity-admin.sh <email> "<full name>"` runs
  identity's `bootstrap-admin` mode once (it does nothing if an ADMIN exists). The password is
  generated into Secret `identity-bootstrap-admin` in `identity-staging` and never printed; read it
  on rocky with
  `sudo -n /usr/local/bin/k3s kubectl -n identity-staging get secret identity-bootstrap-admin -o jsonpath='{.data.password}' | base64 -d`.
- **CI and deploy.**
  - For the admin console, `admin-api-ci` and `admin-web-ci` run a Trivy source scan, a Docker
    build with lint and tests, a Trivy image scan and a smoke test on every branch.
  - On `main` they push `israelhf24/<app>:sha-<commit>-build-<n>` and start
    `staging/<app>-promote`, which checks the build's provenance, sets the image by digest and
    rolls back if the rollout fails.
  - Promotion uses the existing `jenkins-staging` service account; `rbac-jenkins.yaml` lets it
    patch only these two Deployments.
- **First install.** After the first `main` build publishes both images, put their digests in
  `admin-api.yaml` and `admin-web.yaml`, then:

  ```sh
  cd k8s/manifests/admin-staging
  sudo -n /usr/local/bin/k3s kubectl apply -f namespace.yaml
  sudo -n /usr/local/bin/k3s kubectl apply -f networkpolicy.yaml
  sudo -n /usr/local/bin/k3s kubectl apply -f admin-api.yaml -f admin-web.yaml -f rbac-jenkins.yaml -f app-releases.yaml
  ```

- **Public console (owner opt-in).** Never apply the whole directory. Both Secrets must exist
  before applying `admin-public.yaml` or KIC can reject the entire configuration update,
  affecting every route. Keep the NetworkPolicies in place on fresh installs.
  1. From the repo root run `scripts/set-admin-lock.sh` (SSH to rocky by default, or set
     `KUBECTL` for another client). Press Enter for username `tepetl` or choose your own.
     Enter a password of at least 16 characters twice. Repeat to change credentials.
     Add `--rotate-session` to invalidate existing lock cookies and sign everyone out of the lock.
  2. After the script succeeds, on rocky run
     `sudo -n /usr/local/bin/k3s kubectl apply -f k8s/manifests/admin-staging/admin-public.yaml`.
  3. The owner then runs
     `sudo -n /usr/local/bin/k3s kubectl apply -f k8s/manifests/admin-staging/networkpolicy.yaml`.
  4. In a fresh private window open https://nahuatl-api.duckdns.org/admin/ and cancel the
     Basic prompt. Expect 401 there, at `/admin` and under `/admin/assets/`. Without cookies,
     `/api/v1/admin/health` must return JSON:API 401 with “Open /admin/ first.”
     Pass Basic, verify the console loads, then sign in as an ADMIN and check that data loads.
     The lock cookie lets the API use the identity Bearer token.
  5. To close public access run
     `sudo -n /usr/local/bin/k3s kubectl -n admin-staging delete ingress admin-console admin-console-api`
     and verify both routes are gone. Reapplying `admin-public.yaml` reopens them.
- **Open the console by port-forward** from a workstation (two terminals):

  ```sh
  ssh -N -L 127.0.0.1:8088:127.0.0.1:8088 rocky
  ssh rocky 'sudo -n /usr/local/bin/k3s kubectl -n admin-staging port-forward svc/admin-web 8088:80'
  ```

  Then open `http://127.0.0.1:8088/admin/`.

## Jenkins multibranch jobs

`docker/jenkins-controller/jenkins.yaml` defines `<app>-ci` and `staging/<app>-promote` for
`admin-api`, `admin-web`, `goals-service`, `recording-service`, `review-service`,
`corpus-service`, `notification-service` and `audio-cleaning-service`. Jenkins scans GitHub
every 2 minutes and builds every branch. Promotion reads artifacts from the `main` build.

- After changing `jenkins.yaml`, copy `docker/` to `/opt/nahuatl-ci/docker` on rocky, then run
  `docker compose build jenkins-controller && docker compose up -d jenkins-controller`.
- **After restarting the controller:**
  - The `staging` folder is re-declared at start-up, which drops its `staging-kubeconfig`
    credential. Promotions fail with "Could not find credentials entry" until the hourly timer
    re-creates it. Run `systemctl --user start nahuatl-staging-credentials.service` to restore
    it immediately.
  - The first start that *creates* a multibranch job can leave it on disk but not loaded (the
    API answers 404). One more `docker compose restart jenkins-controller` loads it. Check with
    `/api/json?tree=jobs[fullName]`.

## Audio-cleaning worker (phase 8b)

Every take that recording-service stores gets a noise-reduced copy:

```text
recording.contributions --TakeStored--> audio-cleaning-service --TakeCleaned--> audio.cleaned --> corpus-service
                                         |            \--TakeCleaningFailed--> audio.cleaned.dlq
                     reads s3://recordings/original/...   writes s3://cleaned/<method>/aa/bb/<sha>.wav
```

- **Where:** Deployment `audio-cleaning-service` in namespace `audio-cleaning`, on rocky2 (tier
  platform), one pod, `Recreate` rollouts. It is the
  [audio-cleaning-service](https://github.com/israel2403/audio-cleaning-service) image started with
  `python -m audio_cleaning.worker`; the HTTP API in the same image is not deployed.
- **Access:**
  - Kafka user `audio-cleaning-service` (client certificate, listener 9094), allowed to read
    `recording.contributions` as group `audio-cleaning` and write `audio.cleaned` and `audio.cleaned.dlq`.
    corpus-service may read `audio.cleaned`.
  - S3 identity `audio-cleaning`: read `recordings`, read and write `cleaned`.
  - Network policies: no ingress; egress only to the broker on 9094 and the S3 gateway on 8333.
- **Install** (after the KafkaUser and topics in `k8s/manifests/kafka/` are applied):
  `scripts/install-audio-cleaning.sh`. It copies the client certificate and S3 key pair into the
  namespace as Secrets `kafka-client` and `s3-client`, without printing them.
- **Delivery:** at least once. Offsets are committed after the output is acknowledged. A replay
  reuses the stored copy and repeats the same event id, so corpus-service drops it.
- **Failures:**
  - storage unreachable: the worker retries the same take (2 to 60 s apart) and stays healthy, and
    `AudioCleaningBehind` fires after 15 minutes;
  - a take that can never be cleaned (missing or corrupt original, unsupported audio, invalid
    event): one record on `audio.cleaned.dlq` with the error code, contribution, take number and
    source offset, and `AudioCleaningDeadLetters` fires;
  - no ready pod for 10 minutes: `AudioCleaningWorkerDown`.
- **Reading the DLQ:** in Kafka UI, topic `audio.cleaned.dlq` (its user may read every topic).
  Records hold ids, codes and offsets only, never audio.
  To retry after fixing the cause, reset group `audio-cleaning` on `recording.contributions` to the
  `source.offset` in the record; takes already cleaned are not cleaned again.
- **Health:** the worker touches `/tmp/worker-heartbeat` at least every 5 s; the startup, readiness
  and liveness probes check its age.

## Service pipelines

recording, review, corpus, goals and notifications build like the admin apps:

- **Jobs:** each repository has a multibranch job `<service>-ci`, which polls GitHub every
  2 minutes, and `staging/<service>-promote`.
- **Every branch:**
  - pinned JDK 21 and Trivy, plus `nahuatl-shared` built in from the commit in the repository's
    `ci/nahuatl-shared.ref`;
  - Trivy source scan;
  - `./gradlew build` (unit and Testcontainers integration tests);
  - image build and Trivy image scan;
  - a smoke test of the image (readiness UP, an anonymous API request gets 401).
- **On main:**
  - the image is pushed to Docker Hub as `israelhf24/<service>`;
  - the promotion checks that it is main's tip and a successful build with exactly one digest,
    sets the Deployment's image to that digest, and rolls back if the rollout fails;
  - the `jenkins-staging` service account may change only that Deployment's image
    (`k8s/manifests/<namespace>/rbac-jenkins.yaml`).
- **Keep manifests in step:** after a promotion, pin the new digest in the service's manifest.
- **Pull requests:** GitHub Actions runs the same Gradle build as a check.
- **audio-cleaning-service** (Python) differs: Trivy only; lint, mypy and pytest run in the
  Dockerfile's `test` stage, since the agent has no Python; the smoke test checks the API and that
  the worker keeps running with no broker; the promotion targets the worker in `audio-cleaning`.
- **rocky2 needs internet to pull images.** If its USB uplink drops, promotions to corpus, goals
  and notifications fail and roll back.

## Restore drill and contract check

Manifests: `k8s/manifests/drills/`. Both jobs run on rocky.

- **Counts at backup time:** each nightly backup now leaves a record next to its copy, so a restore
  has something to compare against:
  - PostgreSQL: `<db>-<stamp>.counts.json` (row count per table, from the same snapshot as the dump);
  - MongoDB: `corpus-<stamp>.counts.json` (documents per collection, counted before and after the dump);
  - S3: `<bucket>.md5` (the server's hashes).
- **Restore drill:** CronJob `restore-drill`, Sundays at 05:00 Mexico City time.
  - It restores the newest counted dump of each PostgreSQL database and the MongoDB archive into
    throwaway databases inside the pod, never into the application databases.
  - Every table and collection count must match. Five random S3 objects per bucket must match
    their md5.
  - Backups without a counts file are skipped.
  - First run (2026-12-17): every backup restored with matching counts, in 9 s in total.
- **JSON:API contract check:** CronJob `jsonapi-contract`, nightly at 04:30. It sends anonymous
  requests to every public route, through Kong over HTTPS (`--connect-to` the Kong Service, so the
  certificate is verified), and to admin-api directly. Each route must:
  - answer with `application/vnd.api+json`;
  - return `data` on 2xx and `errors[]` (with `status` and `code`) otherwise;
  - answer 415 to a `text/plain` body and 406 to `Accept: text/html`. A JSON:API 401, 404 or 405
    is accepted where auth or routing runs first.
  - Methods a route does not expose get a JSON:API 405 from Kong itself (identity:
    `k8s/manifests/identity-staging/ingress-method-guard.yaml`), not Kong's own 404 page.
- **Alerts:**
  - `RestoreDrillFailed` and `JsonApiContractBroken` fire when the last scheduled run did not
    succeed;
  - `RestoreDrillStale` fires when no drill has succeeded in 8 days.

Run either one now and read the result:

```sh
kubectl -n drills create job --from=cronjob/restore-drill drill-manual-$(date +%H%M)
kubectl -n drills create job --from=cronjob/jsonapi-contract contract-manual-$(date +%H%M)
kubectl -n drills logs job/<job-name> --all-containers --prefix
```

A failed drill means a backup was missing, could not be restored, or differs from its recorded
counts or hashes. From a workstation, `scripts/run-jsonapi-contract.sh` runs the contract check
against the public URL; set `ADMIN_BASE_URL` to an admin-api port-forward to include it.

## Phone alerts (ntfy)

- **ntfy** runs in `monitoring` on rocky2 (`k8s/manifests/monitoring/ntfy.yaml`).
- **Topics:**
  - `alerts`: firing and resolved alerts. Critical alerts are sent at once with priority 5.
    Warnings wait 5 min, are grouped, and are re-sent at most every 4 h.
  - `heartbeat`: the always-firing `Watchdog`, every 12 h. If the phone stops receiving it, the
    alert pipeline itself is broken.
- **Credentials:** `scripts/provision-ntfy-secrets.sh` generates them once (also run by
  `scripts/install-metrics.sh`).
  - `ntfy-phone` holds the read-only phone login.
  - `ntfy-alertmanager` holds Alertmanager's write-only token.
  - `ntfy-server` holds the server config, with password hashes only.
  - Anonymous access is denied.
- **Public route:** `https://ntfy.nahuatl-api.duckdns.org` (`ntfy-public.yaml`).
  - HTTPS only, `GET` only, rate-limited, Let's Encrypt certificate.
  - Only `/alerts/...`, `/heartbeat/...` and `/v1/health` are routed. Publishing is impossible from
    outside; Alertmanager uses the internal Service.
  - The certificate renews through a solver pod, which `acme-solver-from-kong` lets Kong reach
    through the namespace's default-deny policy.
- **Phone app:** add the server `https://ntfy.nahuatl-api.duckdns.org`, user `phone`, and subscribe
  to `alerts` and `heartbeat`.
- **Phone login:** read the password on rocky without echoing it anywhere else:

  ```sh
  sudo -n /usr/local/bin/k3s kubectl -n monitoring get secret ntfy-phone -o jsonpath='{.data.password}' | base64 -d
  ```
- **Test the pipeline** by posting an alert to Alertmanager. A port-forward to
  `svc/metrics-alertmanager` on 9093 is enough:

  ```sh
  curl -H 'Content-Type: application/json' -d '[{"labels":{"alertname":"PhoneTest","severity":"critical"},"annotations":{"summary":"test"}}]' http://127.0.0.1:9093/api/v2/alerts
  ```
