# Staging secrets

Create these on Rocky after applying the namespaces. Keep the generated values out of Git and retain a secure copy of the database credentials for recovery.

```sh
kubectl -n identity-staging create secret generic identity-db \
  --from-literal=username=identity --from-literal=password="$(openssl rand -base64 32)"
kubectl -n identity-staging create secret generic identity-app \
  --from-literal=security-user=ops --from-literal=security-password="$(openssl rand -base64 32)"
```

When the Cloudflare tunnel is ready, run this in Bash. Enter the token at the hidden prompt.

```bash
read -rsp 'Cloudflare tunnel token: ' tunnel_token
printf '\n'
printf '%s' "$tunnel_token" | kubectl -n cloudflared create secret generic cloudflared-token --from-file=token=/dev/stdin
unset tunnel_token
kubectl apply -k k8s/manifests/cloudflared
```

Create the database secret once per database. For password rotation, update the PostgreSQL role, update the Secret, and restart the application pods. PostgreSQL uses the initialization credentials when creating a fresh data directory.
