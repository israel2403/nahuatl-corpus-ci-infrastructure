# Staging secrets

Create these on Rocky after applying the namespaces. Keep the generated values out of Git and retain a secure copy of the database credentials for recovery.

```sh
kubectl -n identity-staging create secret generic identity-db \
  --from-literal=username=identity --from-literal=password="$(openssl rand -base64 32)"
kubectl -n identity-staging create secret generic identity-app \
  --from-literal=security-user=ops --from-literal=security-password="$(openssl rand -base64 32)"
```

Cert-manager creates and renews the `identity-api-tls` Secret from the Ingress configuration.

The DuckDNS token stays in the Rocky user's local configuration. From your terminal on Rocky, with [nsecret](../../tools/nsecret/README.md) installed:

```sh
install -d -m 0700 ~/.config/duckdns
nsecret add DUCKDNS_TOKEN
nsecret inject DUCKDNS_TOKEN --env-file ~/.config/duckdns/env --var DUCKDNS_TOKEN
```

The updater requires the env file to be owned by that user and mode 0600.

Create the database secret once per database. For password rotation, update the PostgreSQL role, update the Secret, and restart the application pods. PostgreSQL uses the initialization credentials when creating a fresh data directory.
