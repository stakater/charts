# Metric fixtures — provenance

Captured **2027-01-02** from a live Harbor **v2.16.0** (`harbor_version="v2.16.0-e69b1bfa"`,
read from `harbor_system_info`).

> **Read this before using the numbers.** These fixtures are **not** an all-healthy
> baseline. They were scraped while the Trivy adapter was scaled to zero (an attempt to
> force a failed scan job), so they contain `harbor_up{component="trivy"} 0` and
> `harbor_health 0`. That was not the plan, but it is **better than the healthy capture it
> replaced**: it is the only witnessed `harbor_up == 0` we have, and it is what proves that
> `harbor_health` is a *composite* that reads 0 when any single component is unwell —
> including one a customer may have switched off on purpose. Both facts changed the design
> of roadmap story 2.1. Everything else in the instance (core, registry, database, redis,
> jobservice, registryctl, portal) was up and serving, with 17 successful `IMAGE_SCAN`
> jobs recorded before the scale-down.

## What was running

Harbor was installed from the **Stakater hardened Harbor chart** (`charts/harbor`,
chart version 0.1.1, appVersion 2.16.0) on a throwaway single-node `kind` cluster, with
these deliberate deviations from its defaults — each one recorded because it affects what
you may conclude from these files:

| Deviation | Why | What it means for the capture |
|---|---|---|
| Container images are **upstream `goharbor/*:v2.16.0`**, not the hardened `ghcr.io/stakater/ubi/harbor-*` | The hardened images are not readable without `read:packages` on the factory's registry | **No effect on metric names or labels.** Both are built from the same Harbor source at the same tag, and every `harbor_*`/`registry_*` series is emitted by that source. What the capture does *not* witness is the hardened images' own behaviour. |
| `replicas: 1` for every part (chart default is 2) | One kind node cannot spread two | Per-pod series appear once. Anything about **aggregation across replicas** is therefore *not* exercised here — which matters for the core's summary metrics (see the caveat in the roadmap, story 1.3). |
| `readOnlyRootFilesystem: false`, patched on after install | Upstream's photon entrypoints `cp` a CA bundle into the root filesystem and crash on a read-only root. The hardened images do not do this — this is one of the shortcomings the hardened chart exists to fix | No effect on metrics. Recorded because it means **this capture did not run under the chart's real security context**. |
| `podSecurityContext.runAsUser: 10000` | Upstream's `trivy-adapter-photon` declares `USER scanner` (non-numeric), which `runAsNonRoot: true` cannot verify | No effect on metrics. |
| Object store is SeaweedFS's S3 gateway, not ODF | No ODF on kind; this is what the hardened chart's own test harness uses | The `driver` label reads **`s3aws`** either way — it names the *Distribution driver*, not the backend product. |
| `networkPolicy.enabled: false` | The scrape came from an ad-hoc pod in the namespace | No effect on metrics. |

## How Harbor was exercised before the scrape

A registry with no traffic emits almost no HTTP or job series, so the instance was driven
first:

- pushed `busybox:1.36`, `alpine:3.20` and `nginx:alpine` into `library`
- pulled `busybox` 5× and read the `alpine` manifest 5×
- requested a manifest that does not exist (to get a `404` on the core)
- created a project `quotatest` with a **1 GiB storage quota**, leaving `library` at the
  **`-1` "no quota" sentinel** — so both shapes of `harbor_project_quota_byte` are present
- scaled the Trivy adapter to zero, to try to force a failed scan job (it did not work —
  Harbor refused the scan at the API instead of enqueueing a job that fails — but it is why
  `harbor_up{component="trivy"}` reads 0)
- triggered **scan-all** and a **garbage collection**
- attempted to register a bogus replication endpoint, which returned **500** — so the core
  has a `5xx` sample

## Files

| File | Endpoint | Lines |
|---|---|---|
| `exporter-metrics.txt` | `ct-harbor-exporter:8001/metrics` | 239 |
| `core-metrics.txt` | `ct-harbor-core:8001/metrics` | 283 |
| `jobservice-metrics.txt` | `ct-harbor-jobservice:8001/metrics` | 147 |
| `registry-metrics.txt` | `ct-harbor-registry:8001/metrics` | 605 |

Note the **path**: the hardened chart gives each part its own `metrics` port 8001 serving
plain `/metrics`. Harbor's documentation describes a single endpoint with a `?comp=`
parameter (`?comp=core`, `?comp=registry`, `?comp=jobservice`); **that form is not what this
chart produces**, and a `ServiceMonitor` written against it would scrape nothing.

## Label values observed — the part that can silently break a rule

Captured verbatim. A rule that filters on a value not in these lists matches no series and
fails silently, so these are the ground truth for every selector in the chart.

- `harbor_up{component}` → `core`, `database`, `jobservice`, `portal`, `redis`, `registry`,
  `registryctl`, `trivy`
- `registry_http_requests_total{handler}` → `base`, `blob`, `blob_upload`,
  `blob_upload_chunk`, `manifest` — **these are the handlers that received traffic, not the
  full set.** `registry_http_in_flight_requests{handler}` shows two more, `catalog` and
  `tags`, which are registered handlers that gain a `requests_total` series the moment
  anyone lists tags or the catalog. A rule must not assume the five are exhaustive.
- `registry_http_requests_total{method}` → **lowercase** `get`, `put`, `post`, `patch`.
  The core's `harbor_core_http_request_total{method}` is **uppercase** `GET`, `PUT`, `POST`,
  `PATCH`, `HEAD`. Same concept, different case, in one chart — a rule that reuses a
  selector between the two matches nothing.
- `registry_http_requests_total{code}` → `200`, `201`, `202`, `401` *(no 5xx occurred on the
  registry during the capture; the `code` label itself is captured)*
- `registry_storage_action_seconds{action}` → `Delete`, `GetContent`, `List`, `Move`,
  `PutContent`, `Stat` — **capitalised**
- `registry_storage_action_seconds{driver}` → `s3aws`
- `registry_storage_cache_total{type}` → `Hit`, `Miss`, `Request` — **capitalised**
- `harbor_core_http_request_total{code}` → `200`, `201`, `202`, `400`, `401`, `404`,
  `422`, `500` (the `400`/`422`/`500` came from a deliberately malformed API call)
- `harbor_task_queue_size{type}` / `harbor_task_queue_latency{type}` → 18 values:
  `AUDIT_LOGS_GDPR_COMPLIANT`, `DEMO`, `EVENT_REPLICATION`, `EXECUTION_SWEEP`,
  `GARBAGE_COLLECTION`, `IMAGE_GC`, `IMAGE_REPLICATE`, `IMAGE_SCAN`, `IMAGE_SCAN_ALL`,
  `P2P_PREHEAT`, `PURGE_AUDIT_LOG`, `REPLICATION`, `RETENTION`, `SCAN_DATA_EXPORT`,
  `SCHEDULER`, `SLACK`, `SYSTEM_ARTIFACT_CLEANUP`, `WEBHOOK`
- `harbor_jobservice_task_total{type}` → `GARBAGE_COLLECTION`, `IMAGE_SCAN` *(only the types
  that actually ran)*
- `harbor_jobservice_task_total{status}` → **`success` only.** See below.

## Three corrections to Harbor's published metrics reference

The documentation at <https://goharbor.io/docs/edge/administration/metrics/> disagrees with
a live v2.16.0 in three places. The capture wins; all three were verified by eye in these
files.

1. **`harbor_core_http_request_total` has a `code` label.** The docs list only `method` and
   `operation`. The live metric carries `code`, `method`, `operation`. This matters a great
   deal — see the note on the upstream mixin in the roadmap.
2. **`harbor_core_http_inflight_requests` has no labels at all.** The docs say `operation`.
   There is therefore no per-operation saturation breakdown on the core.
3. **Seven `harbor_statistics_*` metrics are undocumented.** They exist on the exporter and
   are genuinely useful: `harbor_statistics_total_storage_consumption`,
   `..._total_project_amount`, `..._public_project_amount`, `..._private_project_amount`,
   `..._total_repo_amount`, `..._public_repo_amount`, `..._private_repo_amount`.

Also: the docs give `instance` and `job` as labels on several exporter and jobservice
metrics. Those are added by **Prometheus** at scrape time, not by Harbor; they are correctly
absent from a raw `/metrics` read.

## The one value that is NOT captured, and how it was resolved

`harbor_jobservice_task_total{status}` shows only **`success`** here. Every job that ran
during the capture succeeded, and a failure could not be forced cheaply: scaling the Trivy
adapter to zero did not produce a failed `IMAGE_SCAN` (Harbor refused the scan at the API
with `BAD_REQUEST` rather than enqueueing a job that fails), and a failing replication needs
a second real Harbor to replicate to.

Rather than guess the failure value, it was read from Harbor's source at the tag:

> `src/jobservice/runner/redis.go` at `v2.16.0`, lines 128–155:
> ```go
> metric.JobserviceTotalTask.WithLabelValues(j.Name, "fail").Inc()     // line 128
> metric.JobserviceTotalTask.WithLabelValues(j.Name, "stop").Inc()     // line 147
> metric.JobserviceTotalTask.WithLabelValues(j.Name, "success").Inc()  // line 154
> ```

So the complete set is **`success`, `fail`, `stop`** — lowercase.

**This is worth dwelling on.** Harbor also has a job-status enum in
`src/jobservice/job/status.go` with `SuccessStatus = "Success"`, `ErrorStatus = "Error"`,
`StoppedStatus = "Stopped"` — capitalised, and with `Error` rather than `fail`. That enum is
*not* what the metric emits. Any reasonable guess from the enum, the docs, or convention
(`error`, `failed`, `Error`, `Failure`) produces a selector that matches nothing, forever,
with no error anywhere. The `fail` and `stop` values are therefore allowlisted as
**documented-with-citation**, and the unit tests synthesise them.

## Two more things the capture settled

**The core is in the pull path, not just the token path.** `harbor_core_http_request_total`
carries `operation="v2_blob"`, `"v2_manifest"` and `"v2_blob_upload"` — the core proxies the
whole OCI distribution API. It also answers requests the registry never sees: the capture has
`code="404",method="HEAD",operation="v2_blob"` 168 times on the core and **no 404 at all** on
the registry. Any pull SLI measured only on `registry_*` is measuring one hop in.

**The Trivy adapter does serve `/metrics`** — on its `http` port 8080, HTTP 200. It exposes
**only Go runtime and process metrics** (`go_*`, `process_*`, `promhttp_*`): no scan counters,
no vulnerability-database timestamp, nothing Trivy-specific. Its `/api/v1/metadata` does
report `{"scanner":{"name":"Trivy","vendor":"Aqua Security","version":"v0.76.1"}}`, over HTTP,
not Prometheus. This is what roadmap story 5.2 rests on, and an earlier draft of that story
said the adapter had no metrics endpoint at all, which is wrong — it has one, and it is empty
of anything useful.

## Reproducing

The cluster was torn down after the capture. To redo it, the steps above are the whole
recipe; `../DEPLOY-VALIDATION.md` has the read-only procedure for a real cluster, which is
what must confirm these numbers before any SLO here becomes a commitment.
