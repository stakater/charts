# harbor-observability

Grafana dashboard and Prometheus alerts for **Harbor** — the registry customers pull
Stakater's products from. Built for OpenShift user-workload monitoring with the
grafana-operator.

Watches the Stakater hardened Harbor chart and also an upstream `goharbor/harbor-helm`
install.

- **The why, and every story:** [`docs/roadmap.md`](docs/roadmap.md)
- **What stops it going stale:** [`tests/README.md`](tests/README.md)
- **Where the label values came from:** [`tests/fixtures/README.md`](tests/fixtures/README.md)

Pinned to **Harbor 2.16.0**. Every selector in this chart — every metric name, label name
*and label value* — was verified against a live capture of that release. `tests/validate.sh`
fails if `Chart.yaml`'s `appVersion` and the captured version drift apart, so a Harbor
upgrade forces a re-capture rather than silently invalidating the lot.

---

## ⚠️ Prerequisites — read this first

**Three things must all be true before this chart can fire a single alert, and at the stock
defaults of both charts only the first is.** This is roadmap story 0.1, and it is the most
common way an observability chart installs clean and watches nothing.

| # | Requirement | Hardened Harbor chart default | If missed |
|---|---|---|---|
| 1 | Harbor serves its metrics ports | `metrics.enabled: true` ✅ | — |
| 2 | **Exactly one** set of `ServiceMonitor`s exists | `metrics.serviceMonitor.enabled: **false**` ❌ | Nothing is scraped |
| 3 | `NetworkPolicy` admits Prometheus to port 8001 | `networkPolicy.metricsFrom: **[]**` ❌ | Scrape configured, connection refused |

### 2 — turn on exactly one chart's monitors

Both charts can create `ServiceMonitor`s for the same four endpoints. **Both on doubles
every rate in every rule and panel, with no error reported anywhere.** Both off scrapes
nothing, and the only alert that can fire is `HarborMetricsAbsent`.

- **With the Stakater hardened Harbor chart** (recommended): leave this chart's monitors off
  and set the Harbor chart's `metrics.serviceMonitor.enabled=true`. It ships four — three for
  core, jobservice and registry, plus the exporter's own.
- **Against an upstream `harbor-helm` install**, which ships none: set
  `prometheus.monitors.serviceMonitor.enabled=true` here.

Note this chart's monitors scrape each part's **own port 8001 at plain `/metrics`** — *not*
the `?comp=<part>` form Harbor's documentation describes, which is not what either chart
produces and which would scrape nothing.

### 3 — open the NetworkPolicy

The hardened chart defaults to `networkPolicy.enabled: true` with `metricsFrom: []`, whose
own comment reads *"Only what networkPolicy.metricsFrom names (none: nobody)"*. Set it:

```yaml
# values for the HARBOR chart, not this one
networkPolicy:
  metricsFrom:
    - namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: openshift-user-workload-monitoring
```

### Other requirements

| For | Needs | Default |
|---|---|---|
| The dashboard | grafana-operator, and a Grafana matching `grafana.instanceSelector` | on |
| `HarborRegistryMemoryHigh`, `HarborDegradedRedundancy` | **kube-state-metrics** | **off** |
| `HarborUnreachable`, `HarborCertExpiringSoon` | a **blackbox exporter** + `probe.target` | **off** |

---

## Install

```bash
helm install harbor-obs oci://ghcr.io/stakater/charts/harbor-observability \
  -n <the namespace Harbor runs in> \
  --set harbor.release=<your Harbor release name>
```

The monitoring objects **must** land in Harbor's own namespace so user-workload monitoring
can resolve the scrape targets. `global.namespace` overrides it if you must.

### Outside-in probing (story 6.1) — worth enabling

Everything else in this chart is measured **inside** the cluster and **behind** the Route. A
broken Route, an expired certificate, a DNS failure, or an `externalURL` that does not match
reality produces `ImagePullBackOff` at every customer while `harbor_up` reads all 1s, the
request rate goes flat — indistinguishable from a quiet night — and **nothing else here
fires**.

```yaml
prometheus:
  monitors:
    probe:
      enabled: true
      target: "https://registry.example.com/v2/"
      proberUrl: "prometheus-blackbox-exporter.monitoring:9115"
      module: harbor_v2
```

⚠️ **The blackbox module must accept 401.** An unauthenticated `GET /v2/` answers `401` with
a `Www-Authenticate` challenge — that is the protocol working, not a failure — so a plain
`http_2xx` module reports `probe_success 0` against a perfectly healthy registry:

```yaml
# blackbox exporter config
modules:
  harbor_v2:
    prober: http
    http:
      valid_status_codes: [200, 401]
      fail_if_body_matches_regexp: []
```

---

## Configuration

| Key | Default | What it does |
|---|---|---|
| `global.namespace` | release namespace | Where the objects are created. Must be Harbor's namespace. |
| `harbor.name` | `harbor` | `app.kubernetes.io/name` on Harbor's pods — the **chart** name, not the release. |
| `harbor.release` | `harbor` | `app.kubernetes.io/instance`, i.e. the Harbor release name. |
| `grafana.folder` | `Harbor Observability` | Grafana folder for the dashboard. |
| `grafana.instanceSelector` | `{}` | **Empty on purpose** — see below. Unset resolves to `app: grafana`. |
| `grafana.dashboard.enabled` | `true` | Ship the dashboard. |
| `prometheus.monitors.serviceMonitor.enabled` | `false` | See prerequisite 2. |
| `prometheus.monitors.serviceMonitor.parts` | exporter, core, jobservice, registry | Which parts to scrape. |
| `prometheus.monitors.probe.*` | off | Story 6.1, above. |
| `prometheus.rules.labels` | `{}` | Extra labels on every `PrometheusRule`. |
| `prometheus.rules.minRatePerSecond` | `0.05` | **The floor under every ratio alert.** Without it a registry serving two requests at 03:00, one of which 500s, is at 50% and pages. |
| `prometheus.rules.harbor.<alert>.*` | per alert | `enabled`, `for`, `severity` and thresholds. |

**`grafana.instanceSelector` is deliberately empty.** `matchLabels` is an AND *and* a map, so
a non-empty default would deep-merge with a per-cluster override rather than be replaced — a
cluster asking for `{dashboards: harbor}` would get `{app: grafana, dashboards: harbor}`,
which matches **no** Grafana, the dashboard is never imported, and nothing reports an error
because no Grafana ever saw the CR. The SAAP default is applied in the template instead.
`tests/validate.sh` asserts both halves, and caught exactly this bug during development.

---

## Alerts

24 alerts. `critical` means **customers cannot pull**; everything else is `warning`.

### Area 1 — can customers pull and push?

| Alert | Severity | Fires when | Story |
|---|---|---|---|
| `HarborPullErrorRate` | critical | >5% of the core's `/v2/` requests are **5xx** for 5m | 1.1 |
| `HarborRegistryErrorRate` | warning | >5% of registry blob/manifest reads are 5xx — *which hop*, not the page | 1.1 |
| `HarborRegistrySlowManifests` | warning | p99 manifest read > 2.5s for 15m | 1.2 |
| `HarborCoreSlow` | warning | p90 core `v2_*` duration > 1s for 15m | 1.3 |
| `HarborPushErrorRate` | warning | >5% of blob uploads are 5xx for 10m | 1.4 |

The SLI is measured on the **core's** `v2_*` operations, not the registry's handlers: the
core proxies the whole `/v2/` API and answers 404s the registry never sees, so a
registry-only SLI is one hop short.

**Error-rate alerts select `5..` only, never `4..|5..`.** A `401` is the first leg of every
authenticated pull and push `HEAD` existence-checks return `404` — in our capture those 404s
alone were **16.6%** of core traffic, which is why the upstream Harbor mixin's 15%
4xx-inclusive rule fires on a healthy registry. 4xx is on the dashboard as its own series.

### Area 2 — is Harbor itself up?

| Alert | Severity | Fires when | Story |
|---|---|---|---|
| `HarborComponentDown` | critical | `harbor_up == 0` for core, registry, registryctl, database or redis, 5m | 2.1 |
| `HarborComponentDegraded` | warning | `harbor_up == 0` for portal, jobservice or trivy, 15m | 2.1 |
| `HarborMetricsAbsent` | warning | `harbor_up` is **absent** for 10m | 2.2 |
| `HarborScrapeTargetDown` | warning | a Harbor scrape target is `up == 0` for 10m | 2.2 |
| `HarborExporterErroring` | warning | the metrics handler serves 5xx for 15m | 2.2 |
| `HarborPodRestarting` | warning | >2 restarts in an hour | 2.3 |
| `HarborRegistryMemoryHigh` | warning | registry >85% of its memory limit — **needs KSM, off** | 2.3 |
| `HarborDegradedRedundancy` | warning | available < desired replicas — **needs KSM, off** | 2.3 |

The **severity split is deliberate.** The upstream mixin's equivalent is a flat `critical`
for all eight components; our own capture is the counter-example — the only `harbor_up == 0`
ever witnessed was `component="trivy"` on an instance serving pulls fine, with 17 successful
scans behind it. A flat critical pages at 3am for a scanner restart.

`harbor_up` is the **exporter's** view, cached for `exporter.cacheDuration` (23s by default),
and it **disappears rather than going to 0** when the exporter dies — which is why
`HarborMetricsAbsent` exists, and why `up == 0` and `absent()` are both needed. The hardened
chart runs two of every other part and exactly **one** exporter.

`harbor_health` is deliberately **not** alerted: it is a composite that reads 0 when *any*
component is unwell, including one you disabled on purpose. Dashboard only.

### Area 3 — background work

| Alert | Severity | Fires when | Story |
|---|---|---|---|
| `HarborJobQueueStalled` | warning | a reactive job type's oldest queued job is >1h old, 30m | 3.1 |
| `HarborJobFailureRate` | warning | >10% of a job type's tasks `fail` for 30m | 3.2 |
| `HarborJobNoSuccess` | warning | no successful run of a listed job type in 24h — **off until you set `jobNoSuccess.types`** | 3.2 |

`HarborJobQueueStalled` covers the **reactive** types only (`IMAGE_SCAN`, `WEBHOOK`,
`REPLICATION`, `EVENT_REPLICATION`, `IMAGE_REPLICATE`). All 18 type values exist, but 17 of
18 were idle in the capture, so there is no evidence from which to set 18 thresholds —
`SCHEDULER` is permanently periodic, `GARBAGE_COLLECTION` and `RETENTION` legitimately sit
queued for hours, and `DEMO` is a test fixture.

`HarborJobNoSuccess` exists because the ratio cannot see its own motivating case:
`{status="fail"}` does not exist until the first failure creates it, and `rate()` reports
nothing from one sample — so a daily replication that fails *every* run produces one
increment per day and never trips `HarborJobFailureRate`.

**It ships off, and stays inert until you list the job types**, because no metric says which
types an install is *supposed* to run. With the types unset it would either miss a
never-succeeded replication (an absent series, not a zero) or page for every
configured-but-idle type — a registry with no pushes over a weekend, or a weekly
replication. Only you know which is which.

### Area 4 — will it keep working?

| Alert | Severity | Fires when | Story |
|---|---|---|---|
| `HarborStorageSlow` | warning | p99 object-store `GetContent` > 5s for 15m | 4.1 |
| `HarborProjectQuotaNearlyFull` | warning | a project is >85% of its quota for 1h | 4.2 |
| `HarborProjectQuotaExceeded` | warning | a project is at or over its quota for 15m | 4.2 |

Storage is **latency only** — `registry_storage_action_seconds` has no error or status label,
so storage *failures* are not measurable and surface as registry 5xx instead. The histogram
tops out at `le="10"`, so p99 saturates rather than escalating.

`harbor_project_quota_byte` is **`-1` for "no quota"**, excluded with
`unless on(namespace, project_name)`. Without it, `268000000 >= -1` is true and every
unlimited project fires forever. (The upstream mixin's attempt passes a *metric name* to
`on()`, which takes label names, so its rule matches nothing and can never fire.)

### Area 5 — is the "hardened" claim still true?

| Alert | Severity | Fires when | Story |
|---|---|---|---|
| `HarborScansNotRunning` | warning | artifacts arrived and **no scan ran** in 6h | 5.1 |
| `HarborScanFailureRate` | warning | >10% of scans `fail` for 1h | 5.1 |
| `HarborSelfRegistrationEnabled` | warning | anonymous signup is switched on | 5.3 |

`HarborScansNotRunning` is the **primary** scan alert, and it is shaped the way it is because
the dangerous failure is scans no longer being **enqueued** — scan-on-push switched off, a
broken webhook, a changed policy. That leaves queue latency 0, queue size 0 and a flat task
counter: **identical to a quiet registry**. "Artifacts grew and scans did not" is the only
form that sees it.

### Area 6 — outside-in (needs the probe)

| Alert | Severity | Fires when | Story |
|---|---|---|---|
| `HarborUnreachable` | critical | the public endpoint fails for 5m | 6.1 |
| `HarborCertExpiringSoon` | warning | the TLS certificate expires within 21 days | 6.1 |

---

## Alertmanager — please configure inhibition

A Postgres, Valkey or ODF outage fires many of these at once: `HarborComponentDown` on
several components, `HarborPullErrorRate`, `HarborRegistryErrorRate`, `HarborCoreSlow`,
`HarborJobQueueStalled`, `HarborJobFailureRate`, `HarborScansNotRunning`, plausibly
`HarborStorageSlow` and `HarborPodRestarting`. For a chart whose job is *"which part is at
fault"*, shipping that as nine separate pages is how on-call learns to mute it.

Every rule carries `rulesgroup: harbor` and a `harbor_component` label. Suggested inhibition:

```yaml
inhibit_rules:
  # A component being down explains the ratio and latency alerts it causes.
  - source_matchers: [ 'alertname = HarborComponentDown' ]
    target_matchers: [ 'rulesgroup = harbor', 'severity = warning' ]
    equal: [ 'namespace' ]
  # Nothing Harbor reports is meaningful while its metrics are missing.
  - source_matchers: [ 'alertname = HarborMetricsAbsent' ]
    target_matchers: [ 'rulesgroup = harbor' ]
    equal: [ 'namespace' ]
  # If the Route is down, in-cluster symptoms are noise.
  - source_matchers: [ 'alertname = HarborUnreachable' ]
    target_matchers: [ 'rulesgroup = harbor', 'severity = warning' ]
    equal: [ 'namespace' ]
```

---

## Dashboard

27 panels in 8 rows, top row first: **Can people pull?** · Can the factory push? · The token
path · Object storage · Background work · Is the hardened claim still true? · Capacity and
growth · Workload health. Harbor version changes appear as dashboard annotations, because
every selector here is version-pinned and an upgrade is when that may stop being true.

---

## What this chart *cannot* tell you

Recorded so nobody re-derives the absence. None of these has a Harbor metric on 2.16.0; each
has a tracked follow-up in the internal backlog.

| Gap | Why it matters |
|---|---|
| **Read-only mode** | Silently rejects *every* push. `harbor_system_info` does not expose it. `HarborPushErrorRate` catches the effect, not the cause. |
| **Vulnerability-DB staleness** | A scan against a 3-month-old database reports "clean" for 3 months of CVEs — worse than no scan. The Trivy adapter's `/metrics` holds only Go runtime metrics. |
| **Critical CVE counts, unscanned artifacts** | The actual "hardened" question. Harbor's Security Hub is API-only. |
| **Authentication failures / brute force** | The core's 401s are the token challenge, not failed logins. |
| **Per-client / per-repository attribution** | No `client`, `user`, `robot` or `repository` label anywhere — "is it all customers or one image?" is unanswerable. |
| **Database connection pool** | `maxOpenConns: 900` **per pod** against Postgres's usual 100 default. Use `cloudnative-pg-observability`. |
| **Object-store capacity** | A project quota is not bucket capacity. Use your storage observability. |
| **Rate limiting** | Harbor has no limiter and no metric. Owned by the Route / ingress. |

---

## Local testing

```bash
helm template . -f values-local.yaml    # fast render check
./tests/validate.sh                     # the full offline gate, ~10 layers
./tests/validate_selftest.sh            # proves the gate rejects 16 plausible mistakes
```

See [`tests/README.md`](tests/README.md). **If you add a guard, add its mutation**, or the
guard is untested.
