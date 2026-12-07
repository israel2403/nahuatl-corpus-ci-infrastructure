# Operating Jenkins and K3s on Rocky

## Access Jenkins

From a workstation with access to the Rocky SSH host, open a tunnel and keep the session running:

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:18081:127.0.0.1:8080 rocky
```

Open `http://127.0.0.1:18081/` on the workstation.

## Start and check status

On Rocky, after initial setup:

```sh
nahuatl-ci start
nahuatl-ci status
```

The start command starts all Compose profiles, waits for Jenkins, resumes scheduling, and waits for the CI agent. Check Jenkins Nodes for the staging agent and GitHub Actions Runners for both idle runners. Verify the public registration endpoint with the smoke request in the README.

Docker and K3s run as system services. Compose restarts containers that were running before reboot. If you stopped the stack before rebooting, run `nahuatl-ci start` to start it again. The credential timer runs through the lingering user session.

## Stop or power off

On Rocky, `nahuatl-ci stop` puts Jenkins into quiet mode, waits for active executors to finish, then stops the Compose stack. Staging remains available in K3s. `nahuatl-ci shutdown` also powers off Rocky and takes staging offline.

## Recover the stack

Run these checks on Rocky:

```sh
systemctl status docker k3s
cd /opt/nahuatl-ci/docker
docker compose ps -a
docker compose logs --tail=100 jenkins-controller jenkins-agent jenkins-staging-agent
kubectl get pods -A
kubectl -n identity-staging describe deployment identity-service
kubectl -n identity-staging logs deployment/identity-service
kubectl -n kong get service kong-gateway-proxy
kubectl -n identity-staging get certificates,orders,challenges
systemctl --user status duckdns-update.timer
journalctl --user -u duckdns-update.service -n 10
systemctl --user status nahuatl-staging-credentials.timer
journalctl --user -u nahuatl-staging-credentials.service -n 50
```

- If public HTTPS fails, check that DuckDNS resolves to the current public IPv4, the router forwards TCP 80 and 443 to Rocky, and the `identity-api-tls` certificate is ready. Inspect the cert-manager Challenge if issuance is pending.
- If Jenkins was left quiet after interrupted maintenance, run `nahuatl-ci start`.
- If a staging deployment reports an expired token, run `systemctl --user start nahuatl-staging-credentials.service` and check the journal. If the agent cannot connect to port 6443, check the Rocky firewall rules for its Docker subnet.
- If a runner reports that it needs registration, confirm its named install volume is mounted and inspect its container logs. Re-register using the README if the registration was removed.
- If a promotion fails, check the rollback output and the archived `previous-image.txt`. If needed, restore that image on Rocky with `kubectl -n identity-staging set image deployment/identity-service identity-service='<previous-image>'` and wait for rollout.
- If recovering from disk loss, restore Jenkins home and the PostgreSQL database from backups. Recreate missing Secrets and follow the README for the cluster and CI setup.
