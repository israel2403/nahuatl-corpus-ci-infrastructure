# The same three searches in SPL, LogQL and PPL (phase 7c)

All three stores are fed from the same Kafka topic (`logs.raw`), so the same window must give
the same counts. Checked on 2026-12-19 for 04:09–04:11 UTC, with 8 unauthenticated test requests
sent through Kong (5 to recording-service, 3 to goals-service, each with its own `X-Request-Id`).

| Search | Splunk (SPL) | Loki (LogQL) | OpenSearch (PPL) |
|---|---|---|---|
| 1. HTTP 4xx/5xx per service | recording 5, goals 3 | recording 5, goals 3 | recording 5, goals 3 |
| 2. One request by its id | kong 1, recording 2 | kong 1, recording 2 | kong 1, recording 2 |
| 3. Kong responses ≥ 400 by status | 401: 8, 404: 7 | 401: 8, 404: 7 | 401: 8, 404: 7 |

Two changes from the plan, both because of what the logs contain:
- **"Errors per service" became "HTTP 4xx/5xx per service".** No service logged at ERROR level in
  the day's data, and WARN only during an earlier noisy period.
- **"5xx per Kong route" became "Kong responses ≥ 400 by status".** Kong's access log leaves out
  the URI on purpose (`k8s/helm/kong-values.yaml`), so no store knows the route. Per-route 5xx
  is in Prometheus (`kong_http_requests_total{route,code}`).

## The queries

Window: `START=1797653340`, `END=1797653460` (epoch seconds), request id `b60bce72-…`.
Each query was sent to its store's API: Splunk's REST search export inside the pod, Loki's
`/loki/api/v1/query` (instant query at `END`) and OpenSearch's `_plugins/_ppl`.

### 1. HTTP 4xx/5xx per service

```spl
search index=main earliest=START latest=END "HTTP request completed with status"
| rex field=event.message "status (?<code>\d{3})"
| where code>=400
| stats count by event.service.name
```

```logql
sum by (svc) (
  count_over_time({namespace=~".+"} |~ "completed with status [45][0-9][0-9]"
    | json svc="event.service.name" [2m]))
# instant query at END
```

```ppl
source=logs-*
| where `@timestamp` >= '2026-12-19 04:09:00' and `@timestamp` < '2026-12-19 04:11:00'
    and (like(`event.message`, 'HTTP request completed with status 4%')
      or like(`event.message`, 'HTTP request completed with status 5%'))
| stats count() by `event.service.name`
```

### 2. One request by its id

```spl
search index=main earliest=START latest=END event.request.id="b60bce72-7efd-498c-baa4-01fcc9bc3b5f"
| stats count by event.service.name
```

```logql
sum by (svc) (
  count_over_time({namespace=~".+"} |= "b60bce72-7efd-498c-baa4-01fcc9bc3b5f"
    | json svc="event.service.name" [2m]))
```

```ppl
source=logs-* | where `event.request.id` = 'b60bce72-7efd-498c-baa4-01fcc9bc3b5f'
| stats count() by `event.service.name`
```

### 3. Kong responses ≥ 400 by status

```spl
search index=main earliest=START latest=END namespace=kong event.status>=400
| stats count by event.status
```

```logql
sum by (status) (
  count_over_time({namespace="kong"} | json status="event.status"
    | status != "" | status >= 400 [2m]))
```

```ppl
source=logs-* | where namespace = 'kong' and `event.status` >= 400
    and `@timestamp` >= '2026-12-19 04:09:00' and `@timestamp` < '2026-12-19 04:11:00'
| stats count() by `event.status`
```

## Differences

| | Splunk SPL | Loki LogQL | OpenSearch PPL |
|---|---|---|---|
| **What is indexed** | Every word of every line (inverted index); fields extracted at search time from `_json` | Only the stream labels (`namespace`, `app`, `node`); the line itself is scanned | Every field, mapped at write time (text + keyword) |
| **Typical search** | Free text plus fields, then a pipeline of commands | Pick streams by label first, then filter lines; aggregations are PromQL-style | SQL-like pipeline over typed fields |
| **Time range** | `earliest` / `latest` in the search, or the UI picker | Given by the API call (`time`, `start`, `end`) plus the `[range]` in the query | A `where` on `@timestamp` |
| **Field extraction** | Automatic for JSON; `rex` for anything inside a text field | `| json`, `| logfmt`, `| regexp` in every query | Done when indexing; a field's type is fixed per daily index (the 7a MongoDB `attr.error` conflict) |
| **Numbers** | Compared as numbers when they look like numbers | Labels are strings: `status >= 400` fails on lines without a status unless they are filtered out first (`status != ""`) | Typed: `event.status` is a `long` |
| **Search by id across services** | Fast: the id is an indexed term | Scans every stream in the window (`{namespace=~".+"}`): fine for minutes, slow for days | Fast: `event.request.id.keyword` is a term |
| **Joins** | `join`, `transaction` and `stats by request id` can follow one request through Kong and a service | No joins; correlate by running two queries | Limited (PPL `lookup`/`join` in newer versions) |
| **Cost here** | Up to 3 GiB memory; 500 MB a day under the Free licence; no login on Free | Lightest: small index, cheap storage | 1–2 GiB memory; storage for the full index |

**Conclusion for this platform:** Loki stays the everyday tool, since Grafana already shows
it next to the metrics. OpenSearch is the place for field-level searches over days, such as
"every line of this request" or "counts by status". Splunk's SPL is the most expressive of the three
for following one request across services. But the Free licence has no login and a 500 MB/day
cap, so it stays a study instance that is stopped when not in use.
