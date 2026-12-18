# What if rocky2 dies

rocky2 (`tier=platform`, tainted `nahuatl.dev/internal=true:NoSchedule`) holds the platform's stateful
services. rocky (`tier=apps`, control plane) holds Kong, identity, recording, review, the admin apps,
Jenkins and **every backup**. This runbook covers losing rocky2 for a while (section 2) and for good
(section 3).

## 1. What lives where

| On rocky2 | Data (on rocky2's disk, `/home/k3s-storage`) | Backup on rocky (`/home/k3s-backups/…`) |
|---|---|---|
| SeaweedFS S3 (`recordings`, `cleaned`, `corpus-releases`) | the audio | `storage/<bucket>`, `rclone sync` at 03:30 |
| MongoDB + corpus-service | corpus | `corpus/*.archive.gz` at 03:15 |
| PostgreSQL + goals-service | goals | `goals/*.dump` at 03:00 |
| PostgreSQL + notification-service | notifications | `notifications/*.dump` at 03:00 |
| PostgreSQL (admin-db) | admin projections and assignments | `admin-db/*.dump` at 03:00 |
| Kafka (one combined broker, replication 1), Kafka UI, Strimzi | event log | **none**: rebuilt from the outboxes (step 3.6) |
| Prometheus, Alertmanager, ntfy, blackbox | metrics, alert state | none (disposable) |
| Loki, OpenSearch, Grafana, Fluent Bit | logs | none (disposable) |
| LocalStack (Podman, outside K3s) and the Lambdas | `/var/lib/localstack` | none: Terraform re-creates it |

All of it is 1.6 GB on rocky2. The latest backups are under 30 MB, and the weekly restore drill
restores every database and checks every count in about 9 s.

**What still works without rocky2:** Kong, sign-in (identity), the review queue (review's own
database). **What fails:** storing new recordings (S3), corpus, goals, notifications, every Kafka
event, phone alerts through ntfy, the Lambdas and the Kaggle export.

**Data loss if rocky2's disk is gone:** everything since the last nightly backup (03:00–03:30), up to
about 24 hours. That includes audio uploaded since 03:30: recording's database (on rocky) will list
those takes, but their audio is gone. Events since then are recovered from the outboxes (step 3.6).

## 2. rocky2 is down but not dead

Seen on 2026-12-17/18. rocky2 is a terminal-only laptop with two links, and either can disappear:

- **Wi-Fi** `wlp4s0` (Realtek RTL8821CE, connection `telmex-wifi`, 192.168.1.20, LAN only):
  the cluster runs over it (`node-ip`, `flannel-iface`).
- **USB Ethernet** (`enp5s0f4u2u1`, sometimes renamed `enp4s0f4u2u1`, 192.168.0.104, behind the
  second router): the only internet path, for image pulls.

Steps:

1. Find a way in. Try `ssh rocky2` (192.168.1.20), then `ssh -i ~/.ssh/id_ecdsa_rocky
   isra@192.168.0.104`. rocky2's firewall drops ping, so test with SSH or TCP, not `ping`.
2. `lspci | grep -i network`: if the Wi-Fi card is missing, software cannot bring it back
   (a PCI rescan does nothing). Shut down, unplug the power for 30 s, start again. Check the
   Wi-Fi key or BIOS "WLAN" setting if it stays missing.
3. `nmcli dev`: a present but disconnected link comes back with `sudo nmcli device connect <dev>`.
4. No internet (`ip route | grep default` empty): the USB uplink is down. Pulls fail, so Jenkins
   promotions to corpus, goals and notifications fail and roll back; nothing else breaks.
5. Once `kubectl get node rocky2` is Ready, everything restarts by itself (k3s-agent and the
   LocalStack quadlets are enabled). Strimzi needs about 5 minutes to recreate the Kafka broker;
   its helpers crash-loop until then. Delete `platform-kafka-exporter` if it stays in back-off.
6. Check: every Deployment 1/1, a route per service through Kong answers 401, and
   `sum by (consumergroup) (kafka_consumergroup_lag)` is 0 for corpus, goals, notifier and review.

While rocky2 is away, pods there show `Terminating`. That is cosmetic: they cannot move anywhere
(their volumes are on rocky2) and the data is safe on its disk.

## 3. rocky2 is gone for good

Recovery time: about 2 hours with a replacement machine (most of it installing and joining the
node), about 1 hour on rocky alone.

### 3.1 Choose where the platform runs

- **A replacement machine (preferred):** install Rocky Linux, join it to K3s with rocky2's
  `/etc/rancher/k3s/config.yaml` (from this repository's history and the README), keeping
  `node-label: tier=platform` and the `nahuatl.dev/internal` taint. Every manifest then works
  unchanged.
- **rocky alone:** rocky has room by requests (16 GB allocatable; both nodes request about 8.5 GB
  together), but limits overcommit, so leave observability (Loki, OpenSearch) off.
  - `kubectl label node rocky tier=platform --overwrite`: the platform workloads now fit rocky.
  - That breaks everything pinned to `tier: apps`. List them with
    `grep -rl 'tier: apps\|values: \[apps\]' k8s`: backups, admin apps, drills,
    publish-kaggle, the audio migration job. Remove their node selectors until a second node
    exists, for example
    `kubectl -n goals patch cronjob postgres-backup --type=json -p '[{"op":"remove","path":"/spec/jobTemplate/spec/template/spec/nodeSelector"}]'`.

### 3.2 Remove the dead node

```sh
kubectl delete node rocky2
```

Its pods are gone with it. The PVCs still point at local-path volumes on rocky2: delete each
platform PVC (`kubectl get pvc -A`, the ones whose volume lived on rocky2) so the StatefulSets get
new, empty volumes on the new node.

### 3.3 Re-install the platform, in order

Each install script and manifest is idempotent and documented in the README:

1. `scripts/install-storage.sh` (SeaweedFS), then the bucket and credential setup job.
2. `scripts/install-corpus-db.sh` (MongoDB), the PostgreSQL StatefulSets for goals, notifications
   and admin-db.
3. `scripts/install-kafka.sh`, then the KafkaTopic and KafkaUser resources, then
   `scripts/provision-kafka-client.sh <service>` for each service and restart the clients.
4. `scripts/install-metrics.sh` (alerts and ntfy). Observability later, if there is room.
5. The services (corpus, goals, notifications) come back from their manifests, which pin
   registry digests; nothing needs building.

### 3.4 Restore the data

From the newest files in `/home/k3s-backups/` on rocky, with each service scaled to 0 while it
restores (commands in the README):

- PostgreSQL (goals, notifications, admin-db): *Database backups*, `pg_restore --clean`.
- MongoDB (corpus): *Corpus backups and restore*, `mongorestore --drop`.
- S3 (all three buckets): *Object storage → Backup and restore*, `aws s3 cp --recursive`.

Compare each restore with the backup's `.counts.json` (or `<bucket>.md5`), as the restore drill
does.

### 3.5 LocalStack and the Lambdas

LocalStack ran on rocky2 under Podman. On the new node run `scripts/install-localstack.sh` (it needs
`LOCALSTACK_AUTH_TOKEN`, already in nsecret), then `terraform apply` in the lambdas repository. On
rocky alone, the same install needs the host address and firewall rules adjusted from 192.168.1.20.
Until then, push notifications, the admin summary and the Kaggle export stop; nothing else depends
on them.

### 3.6 Replay the events that were lost with Kafka

The topics come back empty. Every producer keeps its events in an outbox table with
`published_at`:

| Database | Outbox | Where |
|---|---|---|
| identity-staging | `identity_service.outbox` | rocky, intact |
| recording-staging | `recording_service.outbox` | rocky, intact |
| review-staging | `review_service.outbox` | rocky, intact |
| goals | `goals_service.outbox` | restored from the backup |
| admin-db | `admin.assignment_outbox` | restored from the backup |

Mark the events since the backup as unpublished and the relays publish them again; consumers
deduplicate by event ID.

```sh
kubectl -n recording-staging exec postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c \
  "UPDATE recording_service.outbox SET published_at = NULL WHERE created_at > now() - interval '"'"'48 hours'"'"'"'
```

Repeat for the other outboxes, then watch the consumer lag return to 0.

### 3.7 Check

- Every Deployment 1/1, nothing Pending.
- The JSON:API contract check passes: `kubectl -n drills create job --from=cronjob/jsonapi-contract contract-$(date +%s)`.
- A test recording from the phone reaches review and the corpus.
- The next nightly backups run and the next Sunday restore drill passes.

## 4. Known gaps

- Every backup sits on rocky's disk. Losing rocky as well loses everything; there is no off-site
  copy yet.
- Kafka has one broker and no backup; the outbox replay depends on the outboxes being kept long
  enough.
- rocky2's Wi-Fi driver (`rtw88`) runs with power saving on. If the card keeps disappearing, try
  turning it off (`802-11-wireless.powersave 2` on `telmex-wifi`) before replacing hardware.
